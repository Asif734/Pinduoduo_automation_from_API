import Foundation

/// Verified observations survive a chat switch or crash. This is capture evidence,
/// never an authorization to write to a customer or a Codex submission receipt.
struct PDDVerifiedCaptureInbox {
    struct UnassignedEvidence: Codable {
        let messageID: String
        let firstObservedAt: Date
        var message: PDDChatMessage?
    }
    struct Entry: Codable {
        let uid: String
        var locator: PDDConversationLocator
        var messages: [PDDChatMessage]
        var snapshot: PDDAXCaptureDiagnostic.Snapshot
        var unread: Bool
        var capturedAt: Date
        var acknowledged: Bool? = nil
        var firstUnreadCustomerID: String? = nil
        var firstVerifiedProductCardID: String? = nil
        var verifiedUnreadMessageIDs: Set<String>? = nil
    }
    let root: URL
    private var directory: URL { root.appendingPathComponent("capture-inbox", isDirectory: true) }
    private var unassignedDirectory: URL { directory.appendingPathComponent("unassigned", isDirectory: true) }

    private func unassignedURL(_ id: String) -> URL? {
        guard PDDChatParser.nativeMessageMilliseconds(id) != nil else { return nil }
        return unassignedDirectory.appendingPathComponent(id + ".json")
    }

    func unassignedEvidence(messageID: String) throws -> UnassignedEvidence? {
        guard let path = unassignedURL(messageID),
              FileManager.default.fileExists(atPath: path.path) else { return nil }
        let evidence = try JSONDecoder().decode(UnassignedEvidence.self, from: Data(contentsOf: path))
        guard evidence.messageID == messageID else { return nil }
        return evidence
    }

    func observeUnassigned(messageID: String, message: PDDChatMessage?, at date: Date) throws {
        guard let path = unassignedURL(messageID),
              message.map({ $0.id == messageID && $0.sender == .customer }) ?? true else { return }
        var evidence = try unassignedEvidence(messageID: messageID)
            ?? UnassignedEvidence(messageID: messageID, firstObservedAt: date, message: nil)
        if evidence.message == nil { evidence.message = message }
        try FileManager.default.createDirectory(at: unassignedDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(evidence).write(to: path, options: .atomic)
    }

    func finishUnassigned(messageIDs: Set<String>) throws {
        for id in messageIDs {
            guard let path = unassignedURL(id),
                  FileManager.default.fileExists(atPath: path.path) else { continue }
            try FileManager.default.removeItem(at: path)
        }
    }
    private func url(_ uid: String) throws -> URL {
        guard PerUserAXStore.validUID(uid) else { throw PerUserAXStoreError.invalidUID }
        return directory.appendingPathComponent(uid + ".json")
    }
    func load(uid: String, includingAcknowledged: Bool = false) throws -> Entry? {
        let path = try url(uid)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: path))
        guard entry.uid == uid else { throw PerUserAXStoreError.invalidUID }
        return entry.acknowledged == true && !includingAcknowledged ? nil : entry
    }
    func entries(includingAcknowledged: Bool = false, matchingUIDs: Set<String>? = nil) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { path -> Entry? in
                let uid = path.deletingPathExtension().lastPathComponent
                guard matchingUIDs?.contains(uid) ?? true else { return nil }
                // A corrupt customer's inbox must not prevent scanning other customers.
                do { return try load(uid: uid, includingAcknowledged: includingAcknowledged) }
                catch {
                    AutomationStepLog.record(root: root, uid: nil, step: "capture-inbox-read-deferred", detail: "file=\(path.lastPathComponent) \(error.localizedDescription)")
                    return nil
                }
            }.sorted { $0.capturedAt < $1.capturedAt }
    }
    func stage(uid: String, locator: PDDConversationLocator, messages: [PDDChatMessage],
               snapshot: AXNodeSnapshot, unread: Bool, at date: Date,
               firstVerifiedProductCardID: String? = nil, verifiedUnreadMessageID: String? = nil) throws {
        let old = try load(uid: uid)
        let unreadStart = (messages.lastIndex { $0.sender == .service } ?? -1) + 1
        let firstUnreadCustomerID = old?.firstUnreadCustomerID
            ?? (unread ? messages.dropFirst(unreadStart).first { $0.sender == .customer }?.id : nil)
        var verifiedIDs = old?.verifiedUnreadMessageIDs ?? []
        if let verifiedUnreadMessageID { verifiedIDs.insert(verifiedUnreadMessageID) }
        let entry = Entry(uid: uid, locator: locator, messages: Self.merging(old?.messages ?? [], messages),
            snapshot: .init(snapshot), unread: unread || old?.unread == true, capturedAt: old?.capturedAt ?? date,
            firstUnreadCustomerID: firstUnreadCustomerID,
            firstVerifiedProductCardID: old?.firstVerifiedProductCardID ?? firstVerifiedProductCardID,
            verifiedUnreadMessageIDs: verifiedIDs.isEmpty ? nil : verifiedIDs)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: url(uid), options: .atomic)
    }
    func acknowledge(uid: String, capturedIDs: Set<String>) throws {
        guard var entry = try load(uid: uid), Set(entry.messages.map(\.id)).isSubset(of: capturedIDs) else { return }
        // Keep one bounded recovery copy per customer. It is hidden from discovery,
        // but can repair a crash between capture receipts and persisted job creation.
        entry.acknowledged = true
        try JSONEncoder().encode(entry).write(to: url(uid), options: .atomic)
    }
    static func merging(
        _ previous: [PDDChatMessage], _ observed: [PDDChatMessage], preservingRecordedPayloads: Bool = false
    ) -> [PDDChatMessage] {
        var result = previous
        var index = Dictionary(uniqueKeysWithValues: previous.enumerated().map { ($0.element.id, $0.offset) })
        for message in observed {
            if let slot = index[message.id] {
                let recorded = result[slot]
                if (preservingRecordedPayloads || recorded.fromEmojiPreview == true),
                   PDDChatParser.shouldPreserveRecordedEmoji(recorded, of: message) {
                    continue
                }
                if preservingRecordedPayloads, PDDChatParser.shouldPreserveRecordedProductCard(recorded, of: message) {
                    continue
                }
                if recorded.fromProductCard == true, message.fromProductCard == true,
                   Set(message.content.split(separator: "\n")).isSubset(of: recorded.content.split(separator: "\n")) {
                    // A later AX read can omit fields such as the product URL while a card is still queued.
                    continue
                }
                result[slot] = message
            } else {
                index[message.id] = result.count
                result.append(message)
            }
        }
        return result
    }
}
