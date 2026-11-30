import Foundation

enum ChatSender: String, Codable, Equatable, Sendable {
    case customer
    case service
}

enum ChatContentKind: String, Codable, Equatable, Sendable {
    case text
    case image
    case video
    case link

    var supportsAXTextFragmentReordering: Bool { self == .text || self == .link }
}

struct PDDChatMessage: Codable, Equatable, Sendable {
    let id: String
    let sender: ChatSender
    let content: String
    let displayTime: String?
    let kind: ChatContentKind
    let capturedAt: Date
    var fromEmojiPreview: Bool? = nil
    var fromProductCard: Bool? = nil
}

struct PDDChatParseResult: Equatable {
    let messages: [PDDChatMessage]
    let diagnostics: [String]
}
