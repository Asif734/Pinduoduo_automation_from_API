import CryptoKit
import Foundation

struct PDDOfficialEscalation: Codable, Equatable, Sendable {
    let account: String
    let conversationID: String?
    let nickname: String
    let noticeID: String

    private static let titlePrefix = "平台客服协助"
    private static let notice = "消费者求助平台，请尽快联系消费者处理问题"

    var uid: String {
        let identity = conversationID ?? "\(nickname)\n\(noticeID)"
        let material = "\(account)\n\(identity)"
        let digest = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
        return "PDD-OFFICIAL-" + String(digest.prefix(24))
    }

    func identifiesSameNotice(as other: Self) -> Bool {
        noticeID == other.noticeID && couldReferToSameConversation(as: other)
    }

    func couldReferToSameConversation(as other: Self) -> Bool {
        guard account == other.account else { return false }
        if let conversationID, let otherID = other.conversationID { return conversationID == otherID }
        return Self.sameTitle(nickname, other.nickname) || Self.sameTitle(other.nickname, nickname)
    }

    func matches(_ tree: PDDAXSemanticTree, requireUnresolved: Bool = false) -> Bool {
        guard let current = Self.verified(in: tree, matchingNotice: noticeID, requireUnresolved: requireUnresolved),
              identifiesSameNotice(as: current) else { return false }
        return conversationID == nil || conversationID == current.conversationID
    }

    func previousTransferRecipient(in tree: PDDAXSemanticTree) -> String? {
        guard matches(tree), let history = Self.history(in: tree.rootSnapshot),
              let index = history.children.firstIndex(where: { $0.attribute(named: "AXDOMIdentifier") == noticeID })
        else { return nil }
        return history.children.dropFirst(index + 1)
            .flatMap { PDDAXIncomingTransfer.transferNotices(in: $0) }.last?.recipient
    }

    static func isSupportTitle(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(titlePrefix)
    }

    static func paneNoticeIDs(in tree: PDDAXSemanticTree) -> Set<String> {
        guard let history = history(in: tree.rootSnapshot) else { return [] }
        return Set(history.children.filter(isNotice).compactMap { $0.attribute(named: "AXDOMIdentifier") })
    }

    static func paneContainsNotice(in tree: PDDAXSemanticTree) -> Bool {
        history(in: tree.rootSnapshot)?.children.contains(where: isNotice) == true
    }

    static func verified(in tree: PDDAXSemanticTree, matchingNotice: String? = nil,
                         requireUnresolved: Bool = false) -> Self? {
        guard let account = PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot), !account.isEmpty,
              let row = PDDConversationSnapshotLocator.current(in: tree.rootSnapshot),
              isSupportTitle(row.normalizedNickname),
              let pane = uniqueNode(in: tree.rootSnapshot, class: "middle-panel"),
              let header = uniqueNode(in: pane, class: "chatWindowHeader"),
              let history = uniqueNode(in: pane, class: "msg-list"), history.role == "AXList" else { return nil }
        let headerTexts = staticTexts(in: header)
        let titles = Set(headerTexts.filter(isSupportTitle))
        guard containsOfficialBadge(header), titles.count == 1, let title = titles.first,
              sameTitle(title, row.normalizedNickname) else { return nil }
        // Two official rows may have the same mask. The header can bind to a
        // unique label, or to an independently exposed pane conversation ID.
        let paneID = header.attribute(named: "AXDOMIdentifier") ?? pane.attribute(named: "AXDOMIdentifier")
        let exactPaneID = row.normalizedIdentifier.map { $0 == paneID } ?? false
        let rows = PDDConversationSnapshotLocator.all(in: tree.rootSnapshot)
        if let paneID, rows.contains(where: { $0.normalizedIdentifier == paneID }), !exactPaneID { return nil }
        let possibleOwners = rows.filter { sameTitle(title, $0.normalizedNickname) }
        guard exactPaneID || possibleOwners.count == 1 else { return nil }
        let rowID = row.normalizedIdentifier.flatMap { id in
            rows.filter { $0.normalizedIdentifier == id }.count == 1 ? id : nil
        }
        guard let index = history.children.lastIndex(where: { message in
            guard isNotice(message), let id = message.attribute(named: "AXDOMIdentifier"),
                  PDDChatParser.nativeMessageMilliseconds(id) != nil else { return false }
            return matchingNotice == nil || matchingNotice == id
        }), let noticeID = history.children[index].attribute(named: "AXDOMIdentifier") else { return nil }
        guard history.children.filter({ $0.attribute(named: "AXDOMIdentifier") == noticeID }).count == 1 else { return nil }
        if matchingNotice == nil || requireUnresolved, history.children.dropFirst(index + 1).contains(where: {
            !PDDAXIncomingTransfer.transferNotices(in: $0).isEmpty
        }) { return nil }
        return .init(account: account, conversationID: rowID, nickname: row.normalizedNickname, noticeID: noticeID)
    }

    static func history(in root: AXNodeSnapshot) -> AXNodeSnapshot? {
        guard let pane = uniqueNode(in: root, class: "middle-panel"),
              let list = uniqueNode(in: pane, class: "msg-list"), list.role == "AXList" else { return nil }
        return list
    }

    private static func sameTitle(_ header: String, _ row: String) -> Bool {
        if header == row { return true }
        let abbreviated = row.trimmingCharacters(in: CharacterSet(charactersIn: ".…"))
        return abbreviated != row && isSupportTitle(abbreviated) && header.hasPrefix(abbreviated)
    }

    private static func isNotice(_ message: AXNodeSnapshot) -> Bool {
        guard !message.domClasses.contains(where: {
            $0 == "cs-item" || $0 == "good-card" || $0.lowercased().contains("quote")
        }) else { return false }
        if message.role == "AXStaticText" {
            return [message.attribute(named: "AXValue"), message.attribute(named: "AXTitle")]
                .compactMap { $0 }
                .contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "。.")) == notice
                }
        }
        return message.children.contains(where: isNotice)
    }

    private static func containsOfficialBadge(_ node: AXNodeSnapshot) -> Bool {
        let badgeAttributes = ["AXValue", "AXTitle", "AXDescription"]
        return badgeAttributes.contains { node.attribute(named: $0)?.trimmingCharacters(in: .whitespacesAndNewlines) == "官方" }
            || node.children.contains(where: containsOfficialBadge)
    }

    private static func uniqueNode(in root: AXNodeSnapshot, class name: String) -> AXNodeSnapshot? {
        func matches(in node: AXNodeSnapshot) -> [AXNodeSnapshot] {
            if node.domClasses.contains(name) { return [node] }
            return node.children.flatMap { matches(in: $0) }
        }
        let candidates = matches(in: root)
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func staticTexts(in node: AXNodeSnapshot) -> [String] {
        let values = node.role == "AXStaticText"
            ? [node.attribute(named: "AXValue"), node.attribute(named: "AXTitle")].compactMap { $0 }
            : []
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            + node.children.flatMap(staticTexts)
    }
}
