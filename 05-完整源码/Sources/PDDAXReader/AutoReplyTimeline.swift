import CryptoKit
import Foundation

struct ActionableCustomerEvent: Codable, Equatable, Sendable {
    let messageID: String
    let kind: ChatContentKind
    let content: String
    let displayTime: String?
}

struct AutoReplyCursor: Codable, Equatable, Hashable, Sendable {
    let count: Int
    let digest: String

    static let empty = AutoReplyCursor(count: 0, digest: String(repeating: "0", count: 64))
}

struct FrozenCustomerBatch: Codable, Equatable, Sendable {
    let startCursor: AutoReplyCursor
    let endCursor: AutoReplyCursor
    let events: [ActionableCustomerEvent]
    let targetCustomerJSONL: String

    // Internal work marker only. It is never added to the customer's chat history.
    static let incomingHandoffPrefix = "incoming-handoff:"
    var incomingHandoffKey: String? {
        events.first(where: { $0.messageID.hasPrefix(Self.incomingHandoffPrefix) })
            .map { String($0.messageID.dropFirst(Self.incomingHandoffPrefix.count)) }
    }

    var customerMessageIDs: Set<String> {
        Set(events.map(\.messageID).filter { !$0.hasPrefix(Self.incomingHandoffPrefix) })
    }

    static func incomingHandoff(key: String, cursor: AutoReplyCursor) -> Self {
        Self(startCursor: cursor, endCursor: cursor, events: [
            ActionableCustomerEvent(messageID: incomingHandoffPrefix + key,
                                    kind: .text, content: "", displayTime: nil)
        ], targetCustomerJSONL: "")
    }

    func excluding(_ messageIDs: Set<String>) throws -> Self? {
        let retained = events.filter { !messageIDs.contains($0.messageID) }
        guard retained.count != events.count else { return self }
        guard !retained.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let jsonl = try retained.map { event in
            String(decoding: try encoder.encode(event), as: UTF8.self)
        }.joined(separator: "\n")
        return Self(startCursor: startCursor, endCursor: endCursor, events: retained, targetCustomerJSONL: jsonl)
    }
}

enum AutoReplyTimelineError: Error, Equatable {
    case invalidPrefix
    case encodingFailed
}

struct AutoReplyTimeline: Equatable, Sendable {
    let events: [ActionableCustomerEvent]
    let cursor: AutoReplyCursor

    private let prefixCursors: [AutoReplyCursor]
    private let canonicalJSON: [String]

    static func customerEvents(from messages: [PDDChatMessage]) -> [ActionableCustomerEvent] {
        messages.compactMap { message -> ActionableCustomerEvent? in
            guard message.sender == .customer else { return nil }
            return ActionableCustomerEvent(
                messageID: message.id,
                kind: message.kind,
                content: message.content,
                displayTime: message.displayTime
            )
        }
    }

    static func make(messages: [PDDChatMessage]) throws -> AutoReplyTimeline {
        let events = customerEvents(from: messages)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var cursors = [AutoReplyCursor.empty]
        var lines: [String] = []
        var previous = AutoReplyCursor.empty.digest

        for (index, event) in events.enumerated() {
            guard
                let data = try? encoder.encode(event),
                let line = String(data: data, encoding: .utf8)
            else { throw AutoReplyTimelineError.encodingFailed }
            lines.append(line)
            var chained = Data(previous.utf8)
            chained.append(data)
            previous = SHA256.hash(data: chained).map { String(format: "%02x", $0) }.joined()
            cursors.append(AutoReplyCursor(count: index + 1, digest: previous))
        }

        return AutoReplyTimeline(
            events: events,
            cursor: cursors.last ?? .empty,
            prefixCursors: cursors,
            canonicalJSON: lines
        )
    }

    func freeze(after start: AutoReplyCursor) throws -> FrozenCustomerBatch? {
        guard start.count >= 0,
              start.count < prefixCursors.count,
              prefixCursors[start.count] == start
        else { throw AutoReplyTimelineError.invalidPrefix }

        guard start.count < events.count else { return nil }
        return FrozenCustomerBatch(
            startCursor: start,
            endCursor: cursor,
            events: Array(events.dropFirst(start.count)),
            targetCustomerJSONL: canonicalJSON.dropFirst(start.count).joined(separator: "\n")
        )
    }

    func validatesPrefix(_ prefix: AutoReplyCursor) -> Bool {
        guard prefix.count >= 0, prefix.count < prefixCursors.count else { return false }
        return prefixCursors[prefix.count] == prefix
    }

    func prefixCursor(at count: Int) -> AutoReplyCursor? {
        guard count >= 0, count < prefixCursors.count else { return nil }
        return prefixCursors[count]
    }

    /// Only a verified prior customer event is an ordering boundary. A later service
    /// bubble may be a delayed reply to an earlier turn and cannot establish one.
    func nativeCustomerBoundary(after cursor: AutoReplyCursor) -> UInt64? {
        guard validatesPrefix(cursor) else { return nil }
        return events.prefix(cursor.count).compactMap {
            PDDChatParser.nativeMessageMilliseconds($0.messageID)
        }.max()
    }

    func lateHistoryIDs(in messageIDs: Set<String>, after cursor: AutoReplyCursor,
                        preserving verifiedIDs: Set<String> = []) -> Set<String> {
        guard let boundary = nativeCustomerBoundary(after: cursor) else { return [] }
        return Self.lateHistoryIDs(in: messageIDs, among: events, before: boundary, preserving: verifiedIDs)
    }

    static func lateHistoryIDs(in messageIDs: Set<String>, among events: [ActionableCustomerEvent], before nativeBoundary: UInt64,
                               preserving verifiedIDs: Set<String> = []) -> Set<String> {
        let candidates = messageIDs.subtracting(verifiedIDs)
        func isOlder(_ id: String) -> Bool {
            PDDChatParser.nativeMessageMilliseconds(id).map { $0 < nativeBoundary } ?? false
        }
        let nativeHistory = Set(candidates.filter(isOlder))
        let captions = Set(candidates.filter { $0.hasPrefix("pdd-image-caption-") })
        guard !captions.isEmpty else { return nativeHistory }
        let photos = Set(events.lazy.filter {
            $0.kind == .image && !verifiedIDs.contains($0.messageID) && isOlder($0.messageID)
        }.map(\.messageID))
        let linkedCaptions = imageCaptionIDs(attachedTo: photos, in: events.filter {
            captions.contains($0.messageID) || photos.contains($0.messageID)
        })
        return nativeHistory.union(linkedCaptions)
    }

    static func imageCaptionIDs(attachedTo imageIDs: Set<String>, in events: [ActionableCustomerEvent]) -> Set<String> {
        guard !imageIDs.isEmpty else { return [] }
        let images = events.filter { $0.kind == .image && imageIDs.contains($0.messageID) }
        guard !images.isEmpty else { return [] }
        return Set(events.filter { caption in
            caption.messageID.hasPrefix("pdd-image-caption-") && images.contains {
                PDDChatParser.imageCaptionID(imageID: $0.messageID, caption: caption.content) == caption.messageID
            }
        }.map(\.messageID))
    }
}
