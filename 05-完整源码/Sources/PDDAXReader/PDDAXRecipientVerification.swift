import Foundation

/// Recipient identity is independent of OCR and of whether the triggering
/// message is still rendered. A composer alone never establishes identity.
enum PDDAXRecipientVerification {
    enum Assessment {
        case verified(String)
        case rejected(String)

        var reason: String? {
            if case let .verified(reason) = self { return reason }
            return nil
        }
    }

    static func reason(uid: String, locator: PDDConversationLocator? = nil,
                       expectedAXMessageIDs: Set<String> = [], tree: PDDAXSemanticTree) -> String? {
        assess(uid: uid, locator: locator, expectedAXMessageIDs: expectedAXMessageIDs, tree: tree).reason
    }

    static func assess(uid: String, locator: PDDConversationLocator? = nil,
                       expectedAXMessageIDs: Set<String> = [], tree: PDDAXSemanticTree) -> Assessment {
        guard PDDChatParser.activeMessageRoot(in: tree.rootSnapshot) != nil else {
            return .rejected("ambiguous-message-pane")
        }
        if !uid.hasPrefix("PDD-") {
            return PDDCustomerIdentity.resolve(from: tree.rootSnapshot) == uid ? .verified("ax-customer-id") : .rejected("native-customer-id-mismatch")
        }
        guard PDDConversationSnapshotLocator.activeCount(in: tree.rootSnapshot) <= 1 else { return .rejected("multiple-snapshot-active-rows") }
        let semanticRows = (try? PDDAXControlSelection.conversationRows(in: tree.nodes)) ?? []
        let snapshotRows = PDDConversationSnapshotLocator.all(in: tree.rootSnapshot)
        let activeSemanticRows = semanticRows.filter { row in
            tree.nodes.contains { $0.id == row.rowID && $0.domClasses.contains {
                $0 == "active" || $0.contains("selected")
            } }
        }
        guard activeSemanticRows.count <= 1 else { return .rejected("multiple-semantic-active-rows") }
        let snapshotCurrent = PDDConversationSnapshotLocator.current(in: tree.rootSnapshot)
        let semanticCurrent = activeSemanticRows.first.map { PDDConversationLocator(domIdentifier: $0.domIdentifier, nickname: $0.visibleLabel) }
        let snapshotID = PDDConversationSnapshotLocator.activeIdentifier(in: tree.rootSnapshot)
        let semanticID = semanticCurrent?.normalizedIdentifier
        if let snapshotID, let semanticID, snapshotID != semanticID { return .rejected("active-row-id-disagreement") }
        let activeID = snapshotID ?? semanticID
        if let activeID, let expectedID = locator?.normalizedIdentifier {
            return activeID == expectedID ? .verified("ax-conversation-id") : .rejected("stable-id-mismatch")
        }
        if let activeID, uid.hasPrefix("PDD-ID-") {
            return PDDConversationKey.make(locator: .init(domIdentifier: activeID, nickname: "")) == uid
                ? .verified("ax-conversation-id") : .rejected("stable-id-mismatch")
        }
        // Actual customer message IDs survive masked-name changes. A
        // contradictory stable ID or multiple active rows above still vetoes
        // this evidence; display-name mismatches alone must not veto it.
        let actualIDs = PDDChatParser.customerMessageIDs(in: tree.rootSnapshot)
        if !actualIDs.isDisjoint(with: expectedAXMessageIDs) { return .verified("ax-customer-message-id") }
        if let snapshotCurrent, let semanticCurrent,
           snapshotCurrent.normalizedNickname != semanticCurrent.normalizedNickname { return .rejected("active-row-label-disagreement") }
        let current = snapshotCurrent ?? semanticCurrent
        if let current {
            // A visitor label can belong to many people and never proves a recipient.
            guard !PDDConversationIdentityStore.generic(current.nickname),
                  locator.map({ !PDDConversationIdentityStore.generic($0.nickname) }) ?? true else { return .rejected("generic-nickname") }
            if let locator, current.normalizedNickname != locator.normalizedNickname { return .rejected("nickname-mismatch") }
            let nameKey = PDDConversationKey.make(locator: .init(nickname: current.nickname))
            guard locator != nil || nameKey == uid else { return .rejected("nickname-key-mismatch") }
            let semanticCount = semanticRows.filter {
                $0.visibleLabel.trimmingCharacters(in: .whitespacesAndNewlines) == current.normalizedNickname
            }.count
            let snapshotCount = snapshotRows.filter { $0.normalizedNickname == current.normalizedNickname }.count
            if max(semanticCount, snapshotCount) == 1 { return .verified("ax-unique-active-conversation") }
            return .rejected("nickname-not-unique")
        }
        return .rejected("no-active-recipient-proof")
    }
}
