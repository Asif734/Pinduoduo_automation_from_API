import XCTest
@testable import PDDAXReader

final class PDDOfficialEscalationTests: XCTestCase {
    private let notice = "消费者求助平台，请尽快联系消费者处理问题。"
    private let chatName = "平台客服协助真***中"
    private let noticeID = "middlePanel_list_1796023029000"

    func testOfficialNoticeIsVerifiedWithoutUnreadEvidence() {
        let tree = fixture()
        let result = PDDOfficialEscalation.verified(in: tree)
        XCTAssertEqual(result?.conversationID, "official-chat")
        XCTAssertEqual(result?.noticeID, noticeID)
        XCTAssertEqual(result?.account, "当前客服")
    }

    func testCustomerTextAndStaleOrAmbiguousPaneDoNotAuthorizeTransfer() {
        XCTAssertNil(PDDOfficialEscalation.verified(in: fixture(official: false)))
        XCTAssertNil(PDDOfficialEscalation.verified(in: fixture(header: "另一个客户")))
        XCTAssertNil(PDDOfficialEscalation.verified(in: fixture(duplicateLabel: true)))
        XCTAssertNil(PDDOfficialEscalation.verified(in: fixture(message: "引用：\(notice)")))
        XCTAssertNil(PDDOfficialEscalation.verified(in: fixture(messageClass: "cs-item")))
        XCTAssertNil(PDDOfficialEscalation.verified(in: fixture(messageClass: "reply-quote")))
    }

    @MainActor
    func testDiscoveryOpensOfficialRowWithNoRedDotAndRecordsTheAlreadyOpenPane() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = OfficialBackend(available: fixture(selected: false), opened: fixture())
        let unreadScan = NoOfficialUnreadDots()
        let driver = PDDAXConversationDriver(backend: backend, chatStore: .init(rootDirectory: root),
            allowedUIDs: nil, unreadEvidence: unreadScan)

        let first = try await driver.discover()
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.first?.officialEscalation?.noticeID, noticeID)
        XCTAssertEqual(backend.presses, 1)
        XCTAssertFalse(first.first?.hasUnreadEvidence ?? true)
        XCTAssertEqual(unreadScan.scans, 1, "Official inspection must yield to ordinary unread discovery")

        let second = try await driver.discover()
        XCTAssertEqual(second.first?.officialEscalation, first.first?.officialEscalation)
        XCTAssertEqual(backend.presses, 1)
        XCTAssertTrue(try PDDVerifiedCaptureInbox(root: root).entries().isEmpty)
    }

    @MainActor
    func testUnreadOfficialPaneWithNoSidebarBadgeSkipsOrdinaryCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = fixture(sidebarBadge: false)
        let backend = OfficialBackend(available: tree, opened: tree)
        let driver = PDDAXConversationDriver(backend: backend, chatStore: .init(rootDirectory: root),
            allowedUIDs: nil, unreadEvidence: NoOfficialUnreadDots(hasDot: true))

        let result = try await driver.discover()
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.officialEscalation?.noticeID, noticeID)
        XCTAssertEqual(backend.presses, 0)
        XCTAssertTrue(try PDDPendingDiscoveryStore(root: root).load().isEmpty)
    }

    private func fixture(official: Bool = true, header: String? = nil,
                         duplicateLabel: Bool = false, message: String? = nil,
                         selected: Bool = true, sidebarBadge: Bool = true,
                         messageClass: String = "") -> PDDAXSemanticTree {
        func node(_ role: String, _ classes: String = "", id: String? = nil,
                  text: String? = nil, children: [AXNodeSnapshot] = []) -> AXNodeSnapshot {
            var attributes = [("AXDOMClassList", "[\(classes)]")]
            if let id { attributes.append(("AXDOMIdentifier", id)) }
            if let text { attributes.append(("AXValue", text)) }
            return .init(role: role, attributes: attributes, children: children)
        }
        func row(_ id: String, active: Bool) -> AXNodeSnapshot {
            node("AXRow", active ? "chat-item-box, active" : "chat-item-box", id: id, children: [
                node("AXGroup", "chat-nickname", children: [node("AXStaticText", text: chatName)])
            ])
        }
        let rows = [row("official-chat", active: selected)] + (duplicateLabel ? [row("other-chat", active: false)] : [])
        var headerNodes = [node("AXStaticText", text: header ?? chatName)]
        if official { headerNodes.append(node("AXStaticText", text: "官方")) }
        let pane = node("AXGroup", "middle-panel", children: [
            node("AXGroup", "chatWindowHeader", children: headerNodes),
            node("AXList", "msg-list", children: [
                node("AXGroup", "onemsg", id: noticeID, children: [
                    node("AXGroup", messageClass, children: [node("AXStaticText", text: message ?? notice)])
                ])
            ])
        ])
        let children = [node("AXList", "chat-list-box", children: rows)] + (selected ? [pane] : [])
        let root = AXNodeSnapshot(role: "AXWebArea", attributes: [("AXTitle", "当前客服")], children: children)
        let list = AXElementToken(rawValue: 1)
        let conversation = AXElementToken(rawValue: 2)
        return .init(rootSnapshot: root, nodes: [
            .init(id: list, parentID: nil, role: "AXList", value: nil, title: nil, domIdentifier: nil,
                domClasses: ["chat-list-box"], actionNames: [], isSettable: false),
            .init(id: conversation, parentID: list, role: "AXRow", value: chatName, title: nil,
                domIdentifier: "official-chat", domClasses: selected ? ["active"] : [],
                actionNames: ["AXPress"], isSettable: false),
            .init(id: .init(rawValue: 3), parentID: conversation, role: "AXStaticText",
                value: sidebarBadge ? "官方" : nil,
                title: nil, domIdentifier: nil, domClasses: [], actionNames: [], isSettable: false)
        ])
    }
}

@MainActor
private final class OfficialBackend: PDDAXBackend {
    let available: PDDAXSemanticTree
    let opened: PDDAXSemanticTree
    private(set) var presses = 0

    init(available: PDDAXSemanticTree, opened: PDDAXSemanticTree) {
        self.available = available
        self.opened = opened
    }

    func readSemanticTree() throws -> PDDAXSemanticTree { presses == 0 ? available : opened }
    func performPress(_ id: AXElementToken) throws {
        XCTAssertEqual(id.rawValue, 2)
        presses += 1
    }
    func setValue(_ text: String, on id: AXElementToken) throws { XCTFail("Unexpected composer write") }
    func value(of id: AXElementToken) throws -> String { "" }
}

@MainActor
private final class NoOfficialUnreadDots: PDDUnreadEvidenceDetecting {
    let hasDot: Bool
    private(set) var scans = 0
    init(hasDot: Bool = false) { self.hasDot = hasDot }
    func unreadRows(in tree: PDDAXSemanticTree) async throws -> [PDDConversationRow<AXElementToken>] {
        scans += 1
        return try hasDot ? PDDAXControlSelection.conversationRows(in: tree.nodes) : []
    }
}
