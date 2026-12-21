import XCTest
@testable import PDDAXReader

@MainActor
final class PDDAXConversationTransfererTests: XCTestCase {
    private let handoffUID = "PDD-customer"
    private let handoffTarget = "middlePanel_list_1"
    private let handoffReply = "middlePanel_list_2"

    func testRotationSkipsTheSignedInAccountAndMainAccount() async throws {
        let original = transferDialogTree()
        let dialog = PDDAXSemanticTree(rootSnapshot: .init(role: "AXWindow", children: [
            .init(role: "AXWebArea", attributes: [("AXTitle", "客服甲")])
        ]), nodes: original.nodes)
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "客服乙") }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: dialog),
            clicker: clicker, menuSubmitter: clicker, sleep: { _ in })

        let result = try await transferer.transferToAnyHuman(uid: "customer", lease: UIOperationLeaseRegistry().acquire(uid: "customer"))

        XCTAssertEqual(result, .transferred(agentLabel: "客服乙"))
        XCTAssertEqual(clicker.noReasonAnchors.map(\.minY), [220])
    }

    func testReplyHandoffRevealsOffscreenAfterSalesAccountBeforeSelectingIt() async throws {
        let opening = handoffTree()
        let visible = handoffTree(dialog: true)
        let hidden = PDDAXSemanticTree(rootSnapshot: visible.rootSnapshot,
            nodes: visible.nodes.map { $0.id.rawValue == 10
                ? node(10, parent: 8, role: "AXGroup", value: "转移") : $0 })
        let backend = TransferBackendStub(tree: opening)
        backend.onScrollToVisible = { token in
            XCTAssertEqual(token.rawValue, 10)
            backend.tree = visible
            return true
        }
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = hidden }
        }
        backend.onPress = { _ in
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "offscreen-confirmed")])
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })
        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) {
            XCTAssertEqual($0.recipient, "客服乙")
        }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112, 232])
    }

    func testReplyHandoffWaitsForLateRecipientRows() async throws {
        let opening = handoffTree()
        let populated = handoffTree(dialog: true)
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 {
                backend.tree = .init(rootSnapshot: populated.rootSnapshot,
                    nodes: populated.nodes.filter { [0, 1, 2, 3].contains($0.id.rawValue) })
            }
        }
        backend.onPress = { _ in
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "loaded-confirmed")])
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { seconds in
                if seconds == 0.15, backend.tree.nodes.count == 4 { backend.tree = populated }
            })
        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
    }

    func testReplyHandoffScrollsTableWhenRowsAreNotExposedUntilVisible() async throws {
        let opening = handoffTree()
        let populated = handoffTree(dialog: true)
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 {
                backend.tree = .init(rootSnapshot: populated.rootSnapshot,
                    nodes: populated.nodes.filter { ![8, 9, 10, 11, 13].contains($0.id.rawValue) })
            }
        }
        clicker.onScroll = { point, pixels in
            XCTAssertEqual(point, CGPoint(x: 500, y: 210))
            XCTAssertLessThan(pixels, 0)
            backend.tree = populated
            return true
        }
        backend.onPress = { _ in
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "scanned-confirmed")])
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })
        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
    }

    func testReplyHandoffRejectsRecipientWhoseRoleChangesDuringReveal() async throws {
        let opening = handoffTree()
        let populated = handoffTree(dialog: true)
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 {
                backend.tree = .init(rootSnapshot: populated.rootSnapshot, nodes: populated.nodes.map {
                    $0.id.rawValue == 10 ? self.node(10, parent: 8, role: "AXGroup", value: "转移") : $0
                })
            }
        }
        backend.onScrollToVisible = { _ in
            backend.tree = .init(rootSnapshot: populated.rootSnapshot, nodes: populated.nodes.map {
                $0.id.rawValue == 13 ? self.node(13, parent: 8, role: "AXStaticText", value: "售前") : $0
            })
            return true
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })
        do {
            _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
                expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
                lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in XCTFail("Unexpected submission") }
            XCTFail("Expected a precommit failure")
        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112])
        XCTAssertFalse(backend.pressedIDs.map(\.rawValue).contains(101))
    }

    func testOfficialEscalationTransfersWithHiddenPaneAndNoCustomerMessage() async throws {
        let nickname = "平台客服协助真***中"
        let noticeID = "middlePanel_list_1796023029000"
        let escalation = PDDOfficialEscalation(account: "客服甲", conversationID: "official-chat",
            nickname: nickname, noticeID: noticeID)
        func visibleOfficialPane(transfer: Bool) -> PDDAXSemanticTree {
            let notice = AXNodeSnapshot(role: "AXStaticText", attributes: [
                ("AXValue", "消费者求助平台，请尽快联系消费者处理问题。"), ("AXDOMIdentifier", noticeID)
            ])
            let conversation = AXNodeSnapshot(role: "AXRow", attributes: [
                ("AXDOMClassList", "[chat-item-box, active]"), ("AXDOMIdentifier", "official-chat")
            ], children: [
                .init(role: "AXGroup", attributes: [("AXDOMClassList", "[chat-nickname]")],
                    children: [.init(role: "AXStaticText", attributes: [("AXValue", nickname)])])
            ])
            let pane = AXNodeSnapshot(role: "AXGroup", attributes: [("AXDOMClassList", "[middle-panel]")], children: [
                .init(role: "AXGroup", attributes: [("AXDOMClassList", "[chatWindowHeader]")], children: [
                    .init(role: "AXStaticText", attributes: [("AXValue", nickname)]),
                    .init(role: "AXStaticText", attributes: [("AXValue", "官方")])
                ]),
                .init(role: "AXList", attributes: [("AXDOMClassList", "[msg-list]")],
                      children: [notice] + (transfer ? [handoffNotice(id: "official-transfer-confirmed")] : []))
            ])
            return .init(rootSnapshot: .init(role: "AXWebArea", attributes: [("AXTitle", "客服甲")],
                children: [conversation, pane]), nodes: chatTree().nodes)
        }
        let opening = visibleOfficialPane(transfer: false)
        let dialog = handoffTree(dialog: true, historyVisible: false)
        let backend = TransferBackendStub(tree: opening)
        let opener = TransferOpenerStub(tree: opening)
        let clicker = TransferClickerSpy()
        var checkpoint: PDDReplyThenTransferAttempt?
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = dialog }
        }
        backend.onPress = { id in
            XCTAssertEqual(id.rawValue, 101)
            XCTAssertEqual(checkpoint?.recipient, "客服乙")
            backend.tree = visibleOfficialPane(transfer: true)
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: opener,
            clicker: clicker, sleep: { _ in })
        let result = try await transferer.transferOfficialEscalation(escalation, excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: escalation.uid)) {
            checkpoint = $0
        }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertEqual(checkpoint?.baselineTailMessageID, noticeID)
        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112, 232])
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101])
    }

    func testReplyHandoffPassesMappedRemarkToDurableSubmission() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy(backend: backend) { _ in
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "custom-confirmed")])
        }
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
        var checkpoint: PDDReplyThenTransferAttempt?
        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            transferReason: .troubleshootingExhausted,
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { checkpoint = $0 }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertEqual(clicker.reasonTexts, ["故障排查"])
        XCTAssertEqual(checkpoint?.reasonText, "故障排查")
    }

    func testCustomRemarkContinuesAfterSelectedDialogAccessibilityElementsAreRecreated() async throws {
        let opening = handoffTree()
        let dialog = handoffTree(dialog: true)
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        func focusedMenu(value: String) -> PDDAXSemanticTree {
            let footer = PDDAXSemanticNode(id: AXElementToken(rawValue: 204), parentID: .init(rawValue: 201),
                role: "AXGroup", value: nil, title: nil, domIdentifier: nil,
                domClasses: value.isEmpty ? ["edit-submit-span", "disabled"] : ["edit-submit-span"],
                actionNames: ["AXPress"], isSettable: false, frame: .init(x: 575, y: 496, width: 52, height: 40))
            let nodes = [
                node(200, parent: 0, role: "AXGroup", classes: ["transform-list-popover"], frame: .init(x: 417, y: 249, width: 210, height: 291)),
                node(201, parent: 200, role: "AXGroup", classes: ["transfer-remark-edit-box"], frame: .init(x: 418, y: 492, width: 209, height: 48)),
                node(202, parent: 201, role: "AXTextField", value: value, classes: ["el-input__inner"], settable: true, frame: .init(x: 420, y: 496, width: 155, height: 40)),
                node(203, parent: 201, role: "AXStaticText", value: "\(value.utf16.count)/60", frame: .init(x: 432, y: 522, width: 24, height: 12)),
                footer,
                node(205, parent: 204, role: "AXStaticText", value: "发送", frame: .init(x: 588, y: 508, width: 28, height: 17))
            ]
            return .init(rootSnapshot: dialog.rootSnapshot, nodes: dialog.nodes + nodes)
        }
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = dialog }
            if point.y == 516 {
                // Focusing PDD's custom-reason popup recreates the AX wrappers.
                // The same selected after-sales account remains visible.
                backend.retainedElementWasReplaced = true
                backend.tree = focusedMenu(value: "")
            }
        }
        backend.onSetValue = { id, text in
            XCTAssertEqual(id.rawValue, 202)
            backend.tree = focusedMenu(value: text)
        }
        var checkpoint: PDDReplyThenTransferAttempt?
        backend.onPress = { id in
            XCTAssertEqual(id.rawValue, 204)
            XCTAssertEqual(checkpoint?.reasonText, "需要人工客服")
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "custom-confirmed")])
        }
        let reader = TransferReasonReaderStub(lines: [
            .init(text: "催发货", box: .init(x: 432, y: 260, width: 42, height: 18), confidence: 1),
            .init(text: "换货问题", box: .init(x: 432, y: 420, width: 56, height: 18), confidence: 1),
            .init(text: "无原因直接转移", box: .init(x: 432, y: 460, width: 98, height: 18), confidence: 1),
            .init(text: "其它转移原因", box: .init(x: 432, y: 508, width: 80, height: 16), confidence: 1)
        ])
        let submitter = PDDTransferMenuSubmitter(backend: backend, clicker: clicker, reader: reader, sleep: { _ in })
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, menuSubmitter: submitter, sleep: { _ in })
        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            transferReason: .customerExplicitlyRequestedHuman,
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { checkpoint = $0 }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112, 232, 516])
        XCTAssertEqual(backend.writtenValues, ["需要人工客服"])
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [204])
        XCTAssertEqual(checkpoint?.reasonText, "需要人工客服")
    }

    func testReplyHandoffCheckpointsBeforeAReasonThatSubmitsDirectly() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        var attempt: PDDReplyThenTransferAttempt?
        clicker.onClick = { point in
            XCTAssertNil(attempt, "Opening the dialog and selecting a row must precede submission intent")
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
        }
        backend.onPress = { id in
            XCTAssertEqual(id.rawValue, 101)
            XCTAssertEqual(attempt?.recipient, "客服乙")
            XCTAssertEqual(attempt?.baselineTailMessageID, self.handoffReply)
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "transfer-new")])
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })

        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) {
            XCTAssertNil(attempt)
            attempt = $0
        }

        guard case .confirmed(let recipient) = result else { return XCTFail("Expected a new matching transfer notice") }
        XCTAssertEqual(recipient, "客服乙")
        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112, 232])
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101])
    }

    func testReplyHandoffUsesTheOpenDialogWhenChatHistoryIsHidden() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
            if point.y == 232 { backend.tree = self.handoffTree(dialog: true, historyVisible: false) }
        }
        var checkpoint: PDDReplyThenTransferAttempt?
        backend.onPress = { id in
            XCTAssertEqual(checkpoint?.baselineTailMessageID, self.handoffReply)
            switch id.rawValue {
            case 101: backend.tree = self.handoffTree(dialog: true, send: true, historyVisible: false)
            case 102: backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "transfer-new")])
            default: XCTFail("Unexpected AX press")
            }
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })

        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) {
            XCTAssertNil(checkpoint)
            checkpoint = $0
        }

        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101, 102])
    }

    func testReplyHandoffStopsAtFreshExplicitRejectionForTheSelectedRecipient() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
        }
        backend.onPress = { id in
            if id.rawValue == 101 {
                let warning = AXNodeSnapshot(role: "AXAlert", attributes: [("AXValue", "转移给客服乙失败")])
                backend.tree = self.handoffTree(dialog: true, send: true, elsewhere: [warning])
            }
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })
        var checkpoints = 0

        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in checkpoints += 1 }

        guard case .explicitRejection = result else { return XCTFail("Expected explicit platform rejection") }
        XCTAssertEqual(checkpoints, 1)
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101, 103], "The reason and cleanup may be pressed")
    }

    func testReplyHandoffStopsIfTheDialogIsReplacedBeforeSubmission() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
            if point.y == 232 { backend.retainedElementWasReplaced = true }
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })

        do {
            _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
                expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
                lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in
                XCTFail("A replaced dialog must never record submission intent")
            }
            XCTFail("Expected a proven precommit failure")
        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
        XCTAssertTrue(backend.pressedIDs.isEmpty)
    }

    func testReplyHandoffKeepsVerifiedRecipientWhenItsControlMoves() async throws {
        let opening = handoffTree()
        let dialog = handoffTree(dialog: true)
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = dialog }
            if point.y == 232 {
                backend.tree = .init(rootSnapshot: dialog.rootSnapshot, nodes: dialog.nodes.map {
                    $0.id.rawValue == 10
                        ? self.node(10, parent: 8, role: "AXGroup", value: "转移",
                            frame: .init(x: 500, y: 229, width: 48, height: 24)) : $0
                })
            }
        }
        backend.onPress = { _ in
            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "moved-confirmed")])
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })
        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) {
            XCTAssertEqual($0.recipient, "客服乙")
        }
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101])
    }

    func testReplyHandoffStopsIfConversationOrRecipientControlIsReplacedInsideDialog() async throws {
        for changeConversation in [true, false] {
            let opening = handoffTree()
            let backend = TransferBackendStub(tree: opening)
            let clicker = TransferClickerSpy()
            clicker.onClick = { point in
                if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
                if point.y == 232 {
                    if changeConversation {
                        backend.tree = self.handoffTree(target: "middlePanel_list_999", dialog: true)
                    } else {
                        backend.invalidatedControl = .init(rawValue: 10)
                    }
                }
            }
            let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
                clicker: clicker, sleep: { _ in })
            do {
                _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
                    expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
                    lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in XCTFail("Unexpected submission") }
                XCTFail("Expected a precommit failure")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(changeConversation ? "切换了原会话" : "转移控件已更换"))
            }
            XCTAssertFalse(backend.pressedIDs.map(\.rawValue).contains(101))
        }
    }

    func testReplyHandoffStopsIfSelectedRowDisappearsBeforeSubmission() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
            if point.y == 232 {
                let current = backend.tree
                backend.tree = .init(rootSnapshot: current.rootSnapshot,
                    nodes: current.nodes.filter { ![8, 9, 10, 11, 13].contains($0.id.rawValue) })
            }
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })

        do {
            _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
                expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
                lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in
                XCTFail("A missing recipient must never record submission intent")
            }
            XCTFail("Expected a precommit failure")
        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
        XCTAssertFalse(backend.pressedIDs.map(\.rawValue).contains(101))
    }

    func testReplyHandoffClosedDialogWithAStaleOrOutsideNoticeRemainsAmbiguous() async throws {
        let stale = handoffNotice(id: "transfer-old")
        let outside = handoffNotice(id: "unrelated-notice")
        let opening = handoffTree(notices: [stale])
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point.y == 112 { backend.tree = self.handoffTree(dialog: true, notices: [stale]) }
        }
        backend.onPress = { _ in
            backend.tree = self.handoffTree(notices: [stale], elsewhere: [outside])
        }
        let opener = TransferOpenerStub(tree: opening)
        let transferer = PDDAXConversationTransferer(backend: backend, opener: opener, clicker: clicker, sleep: { _ in })
        let lease = UIOperationLeaseRegistry().acquire(uid: handoffUID)
        var checkpoint: PDDReplyThenTransferAttempt?

        let initial = try await transferer.transferReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [], lease: lease) { checkpoint = $0 }
        guard case .ambiguous = initial else { return XCTFail("Dialog closure and old notices cannot confirm transfer") }

        let attempt = try XCTUnwrap(checkpoint)
        backend.tree = handoffTree(target: "middlePanel_list_999", notices: [handoffNotice(id: "wrong-chat")])
        let wrongChat = try await transferer.verifyReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], attempt: attempt, lease: lease)
        guard case .ambiguous = wrongChat else { return XCTFail("Another customer's notice cannot confirm transfer") }

        backend.tree = handoffTree(notices: [stale, handoffNotice(id: "transfer-new")])
        let recheck = try await transferer.verifyReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], attempt: attempt, lease: lease)
        guard case .confirmed(let recipient) = recheck else { return XCTFail("Expected a confirmed delayed notice") }
        XCTAssertEqual(recipient, "客服乙")
        XCTAssertEqual(opener.openedUIDs, [handoffUID])
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101])
    }

    func testReplyHandoffStopsBeforeSelectingRecipientIfChatChangesOnOpen() async throws {
        let opening = handoffTree()
        let backend = TransferBackendStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { _ in backend.tree = self.handoffTree(target: "middlePanel_list_999", dialog: true) }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
            clicker: clicker, sleep: { _ in })

        do {
            _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
                expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
                lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in
                XCTFail("Different chats must never record submission intent")
            }
            XCTFail("Expected a proven precommit failure")
        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112])
        XCTAssertTrue(backend.pressedIDs.isEmpty)
    }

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
        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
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
        let opening = handoffTree()
        let dialog = transferDialogTree()
        let backend = TransferBackendStub(tree: opening)
        let opener = TransferOpenerStub(tree: opening)
        let clicker = TransferClickerSpy(backend: backend)
        clicker.onClick = { point in
            if point == CGPoint(x: 835, y: 112) { backend.tree = dialog }
            if point.y == 192 || point.y == 232 { backend.retainedElementWasReplaced = true }
        }
        var checkpoints = 0
        let transferer = PDDAXConversationTransferer(backend: backend, opener: opener, clicker: clicker,
            menuSubmitter: clicker, sleep: { _ in })
        let lease = UIOperationLeaseRegistry().acquire(uid: "customer")
        do {
            _ = try await transferer.transferDiscoveryTimeout(uid: "customer", excludedRecipients: [], lease: lease,
                open: { opening }, matches: { _ in true }, confirmationMatches: { _ in true },
                beforeSubmitting: { _ in checkpoints += 1 })
            XCTFail("A different chat must prevent final submission")
        } catch {
            XCTAssertTrue(error is PDDTransferPrecommitError)
        }
        XCTAssertEqual(checkpoints, 0)
        XCTAssertTrue(clicker.noReasonAnchors.isEmpty)
        XCTAssertTrue(opener.openedUIDs.isEmpty)
    }

    func testTimeoutWithoutBaselineTailRequiresAReceiptNewerThanCommit() async throws {
        let submittedAt = Date(timeIntervalSince1970: 1_795_000_000)
        let attempt = PDDReplyThenTransferAttempt(recipient: "客服乙", recipientIndex: 1,
            priorNotices: [:], submittedAt: submittedAt, allowsTimestampConfirmation: true)
        let backend = TransferBackendStub(tree: handoffTree())
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: backend.tree),
            clicker: TransferClickerSpy(), sleep: { _ in })
        let lease = UIOperationLeaseRegistry().acquire(uid: "customer")
        let old = handoffTree(notices: [handoffNotice(id: "middlePanel_list_1794999999999")])
        let fresh = handoffTree(notices: [handoffNotice(id: "middlePanel_list_1795000001000")])
        let oldResult = try await transferer.verifyDiscoveryTimeout(uid: "customer", attempt: attempt, lease: lease,
            open: { old }, matches: { _ in true })
        guard case .ambiguous = oldResult else { return XCTFail("Old history cannot confirm a new click") }
        let newResult = try await transferer.verifyDiscoveryTimeout(uid: "customer", attempt: attempt, lease: lease,
            open: { fresh }, matches: { _ in true })
        XCTAssertEqual(newResult, .confirmed(agentLabel: "客服乙"))
    }

    func testReplyHandoffReadOnlyReconciliationUsesRecentNativeNoticeWhenTailIsNoLongerRendered() async throws {
        let submittedAt = Date(timeIntervalSince1970: 1_795_000_000)
        let attempt = PDDReplyThenTransferAttempt(recipient: "客服乙", recipientIndex: 1,
            priorNotices: [:], submittedAt: submittedAt, baselineTailMessageID: "middlePanel_list_1794999990000")
        let backend = TransferBackendStub(tree: handoffTree())
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: backend.tree),
            clicker: TransferClickerSpy(), sleep: { _ in })
        let lease = UIOperationLeaseRegistry().acquire(uid: handoffUID)

        for id in ["middlePanel_list_1794999999000", "middlePanel_list_1795000061000", "stale-notice"] {
            backend.tree = handoffTree(notices: [handoffNotice(id: id)])
            let result = try await transferer.verifyReplyThenHandoff(uid: handoffUID,
                expectedCustomerMessageIDs: [handoffTarget], attempt: attempt, lease: lease)
            guard case .ambiguous = result else { return XCTFail("Unbound transfer receipt cannot confirm the attempt") }
        }
        backend.tree = handoffTree(notices: [handoffNotice(id: "middlePanel_list_1795000001000")])
        let result = try await transferer.verifyReplyThenHandoff(uid: handoffUID,
            expectedCustomerMessageIDs: [handoffTarget], attempt: attempt, lease: lease)
        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
        XCTAssertTrue(backend.pressedIDs.isEmpty)
    }

    func testOpeningFailureIsBoundedAndSavesAXEvidenceWithoutSelectingRecipient() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = TransferBackendStub(tree: chatTree()); let clicker = TransferClickerSpy(backend: backend)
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
        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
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
        let clicker = TransferClickerSpy(backend: backend)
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
        let clicker = TransferClickerSpy(backend: backend) {
            if $0 == 1 {
                backend.tree = .init(rootSnapshot: .init(role: "AXWindow", children: [
                    .init(role: "AXAlert", attributes: [("AXValue", "转移给客服甲失败")])
                ]), nodes: dialog.nodes)
            }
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
        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "主账号") }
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
            ("客服甲", 180), (nil, 220), ("客服乙", 220), ("客服甲", 180), ("客服乙", 220)
        ]
        for (index, step) in expected.enumerated() {
            // Closing the dialog can expose an old notice for the chosen recipient.
            let oldNotice = transferredTree(recipient: "客服乙")
            let initial = step.recipient == nil
                ? PDDAXSemanticTree(rootSnapshot: oldNotice.rootSnapshot, nodes: dialog.nodes) : dialog
            let backend = TransferBackendStub(tree: initial)
            let clicker = TransferClickerSpy(backend: backend) { _ in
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

    private func handoffTree(target: String? = nil, dialog: Bool = false, send: Bool = false, historyVisible: Bool = true,
                             notices: [AXNodeSnapshot] = [], elsewhere: [AXNodeSnapshot] = []) -> PDDAXSemanticTree {
        func message(_ id: String, sender: String) -> AXNodeSnapshot {
            .init(role: "AXGroup", attributes: [("AXDOMClassList", "[onemsg]"), ("AXDOMIdentifier", id)], children: [
                .init(role: "AXGroup", attributes: [("AXDOMClassList", "[\(sender)]")], children: [
                    .init(role: "AXStaticText", attributes: [("AXDOMClassList", "[msg-content-box]"), ("AXValue", "message")])])])
        }
        let history = AXNodeSnapshot(role: "AXList", attributes: [("AXDOMClassList", "[msg-list]")], children: [
            message(target ?? handoffTarget, sender: "buyer-item"), message(handoffReply, sender: "cs-item")
        ] + notices)
        let conversation: [AXNodeSnapshot] = [
            .init(role: "AXGroup", attributes: [("AXDOMClassList", "[chat-item-box, active]"),
                ("AXDOMIdentifier", "chat-\(target ?? handoffTarget)")]),
            .init(role: "AXGroup", attributes: [("AXDOMClassList", "[middle-panel]")], children: [history])
        ]
        let root = AXNodeSnapshot(role: "AXWebArea", attributes: [("AXTitle", "客服甲")],
            children: (historyVisible ? conversation : []) + elsewhere)
        guard dialog else { return .init(rootSnapshot: root, nodes: chatTree().nodes) }
        let menu = PDDAXSemanticNode(id: AXElementToken(rawValue: send ? 102 : 101), parentID: .init(rawValue: 1),
            role: "AXButton", value: send ? "发送" : "无原因直接转移", title: nil, domIdentifier: nil, domClasses: [],
            actionNames: ["AXPress"], isSettable: false,
            frame: send ? .init(x: 610, y: 500, width: 35, height: 20) : .init(x: 430, y: 500, width: 140, height: 20))
        let close = PDDAXSemanticNode(id: AXElementToken(rawValue: 103), parentID: .init(rawValue: 1),
            role: "AXButton", value: "关闭", title: nil, domIdentifier: nil, domClasses: [],
            actionNames: ["AXPress"], isSettable: false)
        return .init(rootSnapshot: root, nodes: transferDialogTree().nodes + [menu, close])
    }

    private func handoffNotice(id: String) -> AXNodeSnapshot {
        .init(role: "AXStaticText", attributes: [
            ("AXValue", "客服甲 将该会话转移给 客服乙，请及时处理"), ("AXDOMIdentifier", id)
        ])
    }

    func testUnconfirmedLegacyTransferDoesNotTryAnotherAccount() async throws {
        let dialog = transferDialogTree()
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy(backend: backend)
        let transferer = PDDAXConversationTransferer(
            backend: backend, opener: TransferOpenerStub(tree: chatTree()),
            clicker: clicker, menuSubmitter: clicker, sleep: { _ in }
        )
        let lease = UIOperationLeaseRegistry().acquire(uid: "PDD-customer")

        let result = try await transferer.transferToAnyHuman(
            uid: "PDD-customer", lease: lease
        )

        XCTAssertEqual(result, .failed("尚未确认选定客服接收转移；停止进一步转移"))
        XCTAssertEqual(clicker.noReasonAnchors.count, 1)
    }

    func testOnlyMainAccountAvailableSkipsTransfer() async throws {
        let dialog = transferDialogTree(onlyMainAccount: true)
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy(backend: backend)
        let transferer = PDDAXConversationTransferer(
            backend: backend, opener: TransferOpenerStub(tree: dialog), clicker: clicker, menuSubmitter: clicker, sleep: { _ in }
        )
        let result = try await transferer.transferToAnyHuman(
            uid: "PDD-customer", lease: UIOperationLeaseRegistry().acquire(uid: "PDD-customer")
        )
        XCTAssertEqual(result, .failed(BilingualText.lines("未找到可转移的售后客服", "No eligible after-sales agent")))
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
            node(1, parent: 0, role: "AXGroup", value: "转移会话", frame: .init(x: 300, y: 80, width: 400, height: 500)),
            node(2, parent: 1, role: "AXTextField", value: "请输入内容", settable: true),
            node(3, parent: 1, role: "AXTable", frame: .init(x: 350, y: 130, width: 300, height: 160)),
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
    var retainedElementWasReplaced = false
    var invalidatedControl: AXElementToken?
    var foregroundPreparations = 0
    var onPrepare: (() -> Void)?
    var pressedIDs: [AXElementToken] = []
    var onPress: ((AXElementToken) -> Void)?
    var onSetValue: ((AXElementToken, String) -> Void)?
    var writtenValues: [String] = []
    var onScrollToVisible: ((AXElementToken) -> Bool)?
    var tree: PDDAXSemanticTree
    init(tree: PDDAXSemanticTree) { self.tree = tree }
    func prepareForeground() async throws { foregroundPreparations += 1; onPrepare?() }
    func readSemanticTree() throws -> PDDAXSemanticTree { tree }
    func bindElement(_ id: AXElementToken) throws -> @MainActor (AXElementToken) -> Bool {
        let replacedAtBinding = retainedElementWasReplaced
        return { $0 == id && $0 != self.invalidatedControl && self.retainedElementWasReplaced == replacedAtBinding }
    }
    func performPress(_ id: AXElementToken) throws { pressedIDs.append(id); onPress?(id) }
    func scrollToVisible(_ id: AXElementToken) throws -> Bool { onScrollToVisible?(id) ?? false }
    func setValue(_ text: String, on id: AXElementToken) throws { writtenValues.append(text); onSetValue?(id, text) }
    func value(of id: AXElementToken) throws -> String { tree.nodes.first(where: { $0.id == id })?.value ?? "" }
}

@MainActor private final class TransferReasonReaderStub: PDDTransferMenuReading {
    let lines: [PDDOCRLine]
    init(lines: [PDDOCRLine]) { self.lines = lines }
    func controls(anchor: CGRect) async throws -> [PDDOCRLine] { lines }
}

@MainActor
private final class TransferOpenerStub: PDDConversationOpening {
    func openOfficialEscalation(_ escalation: PDDOfficialEscalation) async throws -> PDDAXSemanticTree {
        tree
    }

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
    var onScroll: ((CGPoint, Int32) -> Bool)?
    private let onSubmit: (Int) -> Void
    private(set) var clickedPoints: [CGPoint] = []
    private(set) var noReasonAnchors: [CGRect] = []
    private(set) var reasonTexts: [String?] = []
    private let backend: TransferBackendStub?
    init(backend: TransferBackendStub? = nil, onSubmit: @escaping (Int) -> Void = { _ in }) {
        self.backend = backend
        self.onSubmit = onSubmit
    }
    func click(at point: CGPoint) throws { clickedPoints.append(point); onClick?(point) }
    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool { onScroll?(point, pixels) ?? true }
    func submit(uid: String, anchor: CGRect, lease: UIOperationLease) async throws {
        noReasonAnchors.append(anchor)
        onSubmit(noReasonAnchors.count)
    }
    func submit(uid: String, reasonText: String?, lease: UIOperationLease,
                recipientAnchor: (PDDAXSemanticTree) throws -> CGRect,
                beforeSubmitting: (PDDAXSemanticTree, String?) throws -> Void) async throws {
        let tree = try XCTUnwrap(backend).tree
        let anchor = try recipientAnchor(tree)
        reasonTexts.append(reasonText)
        try beforeSubmitting(tree, reasonText)
        try await submit(uid: uid, anchor: anchor, lease: lease)
    }
}
