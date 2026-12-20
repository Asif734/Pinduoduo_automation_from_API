import CryptoKit
import Foundation

enum PDDChatParser {
    static func parse(root: AXNodeSnapshot, capturedAt: Date = Date()) -> PDDChatParseResult {
        guard let root = activeMessageRoot(in: root) else {
            return PDDChatParseResult(messages: [], diagnostics: ["聊天消息区域缺失或存在多个区域"])
        }
        var messages: [PDDChatMessage] = []
        var diagnostics: [String] = []
        visit(root, capturedAt: capturedAt, messages: &messages, diagnostics: &diagnostics)
        return PDDChatParseResult(messages: messages, diagnostics: diagnostics)
    }

    /// The full AX window can include sidebar records and hidden chat lists.
    /// Collect messages only from the unique active chat's history when the
    /// application supplies that structure. Standalone message snapshots are
    /// also supported for diagnostics and older AX captures.
    static func activeMessageRoot(in root: AXNodeSnapshot) -> AXNodeSnapshot? {
        func matches(in node: AXNodeSnapshot, where predicate: (AXNodeSnapshot) -> Bool) -> [AXNodeSnapshot] {
            if predicate(node) { return [node] }
            return node.children.flatMap { matches(in: $0, where: predicate) }
        }
        func isPane(_ node: AXNodeSnapshot) -> Bool {
            node.domClasses.contains("middle-panel") || node.domClasses.contains("chat-panel")
        }
        func isList(_ node: AXNodeSnapshot) -> Bool {
            node.domClasses.contains("msg-list") || node.attribute(named: "AXDOMIdentifier") == "msgListContainer"
        }
        let panes = matches(in: root, where: isPane)
        guard panes.count <= 1 else { return nil }
        let lists = matches(in: panes.first ?? root, where: isList)
        guard lists.count <= 1 else { return nil }
        return lists.first ?? panes.first ?? root
    }

    static func customerMessageIDs(in root: AXNodeSnapshot) -> Set<String> {
        var ids = Set(parse(root: root).messages.filter { $0.sender == .customer }.map(\.id))
        if let id = emptyCustomerTailID(in: root) { ids.insert(id) }
        return ids
    }

    /// PDD can expose a real customer bubble while omitting its content.
    /// Its native ID is usable for identity even before the body is readable.
    static func emptyCustomerTailID(in root: AXNodeSnapshot) -> String? {
        func lastBubble(in node: AXNodeSnapshot) -> AXNodeSnapshot? {
            if node.domClasses.contains("onemsg") {
                return containsClass("buyer-item", in: node) || containsClass("cs-item", in: node) ? node : nil
            }
            return node.children.reversed().lazy.compactMap { lastBubble(in: $0) }.first
        }
        guard let activeRoot = activeMessageRoot(in: root),
              let bubble = lastBubble(in: activeRoot),
              containsClass("buyer-item", in: bubble), !containsClass("cs-item", in: bubble),
              let id = bubble.attribute(named: "AXDOMIdentifier"), nativeMessageMilliseconds(id) != nil,
              case .failure = parseMessage(bubble, capturedAt: .distantPast) else { return nil }
        return id
    }

    static func nativeMessageMilliseconds(_ id: String) -> UInt64? {
        guard let value = PDDAXSnapshotOrder.messageOrdinal(from: id),
              (1_000_000_000_000...9_999_999_999_999).contains(value),
              id == "middlePanel_list_\(value)" else { return nil }
        return value
    }

    static func imageCaptionID(imageID: String, caption: String) -> String {
        let digest = SHA256.hash(data: Data("\(imageID)\u{1f}\(caption)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "pdd-image-caption-" + digest
    }

    static func isEmojiPreview(_ value: String) -> Bool {
        if value.hasPrefix("["), value.hasSuffix("]") {
            let nonEmoji: Set<String> = [
                "图片", "视频", "语音", "音频", "文件", "链接", "商品", "商品卡片",
                "订单", "订单卡片", "订单消息", "卡片", "位置", "红包", "系统消息", "撤回消息"
            ]
            return value.dropLast().split(separator: "]", omittingEmptySubsequences: false).allSatisfy { part in
                let label = part.dropFirst()
                return part.hasPrefix("[") && !label.isEmpty && label.count <= 24
                    && label.allSatisfy(\.isLetter) && !nonEmoji.contains(String(label))
            }
        }
        return !value.isEmpty && value.allSatisfy { character in
            character.unicodeScalars.contains { $0.properties.isEmoji && $0.value > 0x7F }
                || character.unicodeScalars.contains { $0.value == 0x20E3 }
        }
    }

    private static func visit(
        _ node: AXNodeSnapshot,
        capturedAt: Date,
        messages: inout [PDDChatMessage],
        diagnostics: inout [String]
    ) {
        if node.domClasses.contains("onemsg") {
            switch parseMessage(node, capturedAt: capturedAt) {
            case .success(let message):
                messages.append(message)
                if message.sender == .customer, message.kind == .image,
                   let caption = imageCaption(in: node) {
                    messages.append(.init(id: imageCaptionID(imageID: message.id, caption: caption),
                        sender: .customer, content: caption, displayTime: message.displayTime,
                        kind: .text, capturedAt: capturedAt))
                }
            case .failure(let reason):
                let identifier = node.attribute(named: "AXDOMIdentifier") ?? "无消息 ID"
                diagnostics.append("跳过 \(identifier)：\(reason)")
            }
            return
        }

        for child in node.children {
            visit(child, capturedAt: capturedAt, messages: &messages, diagnostics: &diagnostics)
        }
    }

    private enum MessageResult {
        case success(PDDChatMessage)
        case failure(String)
    }

    private static func parseMessage(_ node: AXNodeSnapshot, capturedAt: Date) -> MessageResult {
        let hasCustomer = containsClass("buyer-item", in: node)
        let hasService = containsClass("cs-item", in: node)
        guard hasCustomer != hasService else {
            return .failure(hasCustomer ? "同时存在客户和客服标记" : "没有发送方标记")
        }
        let sender: ChatSender = hasCustomer ? .customer : .service
        let card = hasCustomer ? firstNode(inClass: "good-card", node: node) : nil

        var contentRoots: [AXNodeSnapshot] = []
        collectContentRoots(in: node, into: &contentRoots)
        if contentRoots.isEmpty {
            if containsExplicitVideo(in: node) {
                contentRoots = [node]
            } else {
                collectInlineEmoji(in: node, into: &contentRoots)
            }
        }
        let isVideo = contentRoots.contains { containsVideo(in: $0) }
        let isImage = !isVideo && contentRoots.contains(where: containsPhoto)

        var values: [String] = []
        var hasLink = false
        if !isImage && !isVideo {
            for contentRoot in contentRoots {
                collectVisibleContent(in: contentRoot, values: &values, hasLink: &hasLink)
            }
        }
        values = orderedUnique(values.map(normalize).filter { !$0.isEmpty })

        let kind: ChatContentKind
        let content: String
        if let card {
            guard let body = productCardBody(card) else { return .failure("商品卡片正文为空") }
            kind = .link
            content = body
        } else if isVideo {
            kind = .video
            content = "[视频]"
        } else if isImage {
            kind = .image
            content = "[图片]"
        } else {
            guard !values.isEmpty else { return .failure("消息正文为空") }
            kind = hasLink ? .link : .text
            let body = values.joined(separator: "\n")
            let cleaned = PDDMessageBodyText.serviceBodyWithoutReadStatus(body)
            content = sender == .service && !cleaned.isEmpty ? cleaned : body
        }

        let displayTime = firstVisibleValue(inClass: "message-time", node: node)
        let rawDOMIdentifier = node.attribute(named: "AXDOMIdentifier")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let messageID: String
        if let rawDOMIdentifier, !rawDOMIdentifier.isEmpty {
            if rawDOMIdentifier.hasPrefix("middlePanel_list_") {
                messageID = rawDOMIdentifier
            } else {
                let digest = SHA256.hash(data: Data(rawDOMIdentifier.utf8))
                    .map { String(format: "%02x", $0) }.joined()
                messageID = "pdd-dom-" + digest
            }
        } else {
            messageID = fallbackID(sender: sender, kind: kind, time: displayTime, content: content)
        }

        return .success(PDDChatMessage(
            id: messageID,
            sender: sender,
            content: content,
            displayTime: displayTime,
            kind: kind,
            capturedAt: capturedAt,
            fromProductCard: card == nil ? nil : true
        ))
    }

    private static func productCardBody(_ card: AXNodeSnapshot) -> String? {
        let identifier = firstNode(inClass: "good-id", node: card)
            .flatMap { visibleValues(in: $0).joined(separator: " ").split { !$0.isASCII || !$0.isNumber }.first }
            .map(String.init)
        let name = firstVisibleValue(inClass: "good-name", node: card)
        let intro = firstNode(inClass: "good-intro", node: card).map {
            visibleValues(in: $0).joined(separator: " ")
        }.flatMap { $0.isEmpty ? nil : $0 }
        let detail = firstNode(inClass: "good-detail", node: card)
        let link = ["AXURL", "AXValue"].lazy.compactMap { detail?.attribute(named: $0) }.map(normalize)
            .first { value in
                guard let url = URL(string: value), url.host != nil else { return false }
                guard let scheme = url.scheme?.lowercased() else { return false }
                return scheme == "https" || scheme == "http"
            }
        let summary = name == nil && intro == nil ? detail?.attribute(named: "AXDescription").map(normalize) : nil
        let parts = [
            identifier.map { "商品ID：\($0)" },
            name.map { "商品名称：\($0)" },
            intro.map { "价格：\($0)" },
            summary,
            link.map { "链接：\($0)" }
        ].compactMap { $0 }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return (["[商品卡片]"] + parts).joined(separator: "\n")
    }

    private static func containsVideo(in node: AXNodeSnapshot) -> Bool {
        if containsExplicitVideo(in: node) { return true }

        var hasThumbnail = false
        var hasDuration = false
        func scan(_ current: AXNodeSnapshot) {
            if current.role.caseInsensitiveCompare("AXImage") == .orderedSame,
               !isInlineEmoji(current),
               !current.domClasses.contains(where: { $0.lowercased().contains("avatar") }) {
                hasThumbnail = true
            }
            for (_, rawValue) in current.attributes {
                let value = normalize(rawValue)
                if value.range(of: #"^(?:\d{1,2}:)?\d{1,2}:\d{2}$"#, options: .regularExpression) != nil {
                    hasDuration = true
                }
            }
            for child in current.children { scan(child) }
        }
        scan(node)
        return hasThumbnail && hasDuration
    }

    static func isInlineEmoji(role: String, classes: Set<String>) -> Bool {
        role == "AXImage" && !classes.isDisjoint(with: ["emojione", "emoji", "emoticon"])
    }

    private static func isInlineEmoji(_ node: AXNodeSnapshot) -> Bool {
        guard node.role == "AXImage" else { return false }
        return isInlineEmoji(role: node.role, classes: node.domClasses)
            || node.attribute(named: "AXURL").map(isEmojiAssetURL) == true
    }

    private static func collectInlineEmoji(in node: AXNodeSnapshot, into result: inout [AXNodeSnapshot]) {
        if isInlineEmoji(node) {
            result.append(node)
        } else {
            for child in node.children { collectInlineEmoji(in: child, into: &result) }
        }
    }

    private static func containsPhoto(_ node: AXNodeSnapshot) -> Bool {
        if node.domClasses.contains("image-msg") {
            var foundEmoji = false
            var foundOtherImage = false
            func scan(_ current: AXNodeSnapshot) {
                if current.role == "AXImage" {
                    if isInlineEmoji(current) { foundEmoji = true }
                    else { foundOtherImage = true }
                }
                for child in current.children { scan(child) }
            }
            scan(node)
            return !foundEmoji || foundOtherImage
        }
        return node.children.contains(where: containsPhoto)
    }

    private static func emojiAssetURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.lowercased() == "commimg.pddpic.com", url.user == nil, url.password == nil,
              url.path.hasPrefix("/upload/emojione/") else { return nil }
        return url
    }

    static func isEmojiAssetURL(_ raw: String) -> Bool {
        emojiAssetURL(raw) != nil
    }

    private static func emojiFromAsset(_ raw: String) -> String? {
        guard let url = emojiAssetURL(raw) else { return nil }
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")
        let scalars = parts.compactMap { UInt32($0, radix: 16).flatMap(UnicodeScalar.init) }
        guard scalars.count == parts.count, scalars.contains(where: { $0.properties.isEmoji }) else { return nil }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func inlineEmojiText(_ node: AXNodeSnapshot) -> String {
        for key in ["AXDescription", "AXTitle", "AXValue"] {
            if let raw = node.attribute(named: key) {
                let label = normalize(raw)
                if !label.isEmpty, !looksLikeURL(label), !label.hasPrefix("/") { return label }
            }
        }
        return node.attribute(named: "AXURL").flatMap(emojiFromAsset) ?? "[表情]"
    }

    // Preserve the exact representation already recorded for emoji rows.
    // Changing a recorded row would invalidate the local cursor and hosted history.
    static func shouldPreserveRecordedEmoji(_ previous: PDDChatMessage, of observed: PDDChatMessage) -> Bool {
        guard previous.sender == observed.sender else { return false }
        if previous.fromEmojiPreview == true { return observed.kind == .text }
        guard previous.kind == .link,
              previous.content.contains("/upload/emojione/"), observed.kind.supportsAXTextFragmentReordering else { return false }
        let previousFragments = previous.content.components(separatedBy: "\n")
        let remaining = previousFragments.filter { !isEmojiAssetURL($0) }
        guard remaining.count < previousFragments.count else { return false }
        let body = remaining.isEmpty
            ? previousFragments.compactMap(emojiFromAsset).joined(separator: "\n")
            : remaining.joined(separator: "\n")
        return PDDMessageBodyText.sameAXTextFragments(body, observed.content)
    }

    static func shouldPreserveRecordedProductCard(_ previous: PDDChatMessage, of observed: PDDChatMessage) -> Bool {
        previous.sender == .customer && observed.sender == .customer
            && previous.kind.supportsAXTextFragmentReordering && observed.kind.supportsAXTextFragmentReordering
            && (previous.fromProductCard == true || observed.fromProductCard == true)
    }

    private static func imageCaption(in node: AXNodeSnapshot) -> String? {
        var roots: [AXNodeSnapshot] = []
        collectContentRoots(in: node, into: &roots)
        var values: [String] = []
        func visit(_ current: AXNodeSnapshot) {
            guard current.role != "AXImage", current.role != "AXButton",
                  current.domClasses.isDisjoint(with: ["read-status", "message-status", "msg-read-status"]) else { return }
            if current.role == "AXStaticText" {
                let text = normalize(current.attribute(named: "AXValue") ?? current.attribute(named: "AXTitle") ?? "")
                if !text.isEmpty && text != "[图片]" { values.append(text) }
            }
            for child in current.children { visit(child) }
        }
        roots.forEach(visit)
        let caption = orderedUnique(values).joined(separator: "\n")
        return caption.isEmpty ? nil : caption
    }

    private static func containsExplicitVideo(in node: AXNodeSnapshot) -> Bool {
        if node.domClasses.contains(where: {
            let value = $0.lowercased()
            return value.contains("video") && !value.contains("avatar")
        }) { return true }
        return node.children.contains(where: containsExplicitVideo)
    }

    private static func collectContentRoots(
        in node: AXNodeSnapshot,
        into roots: inout [AXNodeSnapshot]
    ) {
        if node.domClasses.contains("msg-content-box") {
            roots.append(node)
            return
        }
        if node.domClasses.contains("msg-content") {
            var boxes: [AXNodeSnapshot] = []
            for child in node.children {
                collectMessageContentBoxes(in: child, into: &boxes)
            }
            roots.append(contentsOf: boxes.isEmpty ? [node] : boxes)
            return
        }
        for child in node.children {
            collectContentRoots(in: child, into: &roots)
        }
    }

    private static func collectMessageContentBoxes(
        in node: AXNodeSnapshot,
        into boxes: inout [AXNodeSnapshot]
    ) {
        if node.domClasses.contains("msg-content-box") {
            boxes.append(node)
            return
        }
        for child in node.children {
            collectMessageContentBoxes(in: child, into: &boxes)
        }
    }

    private static func collectVisibleContent(
        in node: AXNodeSnapshot,
        values: inout [String],
        hasLink: inout Bool
    ) {
        if isInlineEmoji(node) {
            values.append(inlineEmojiText(node))
            return
        }
        let allowedNames: Set<String> = ["AXValue", "AXTitle", "AXDescription", "AXURL"]
        for (name, rawValue) in node.attributes where allowedNames.contains(name) {
            let value = normalize(rawValue)
            guard !value.isEmpty else { continue }
            if name == "AXURL" && !looksLikeURL(value) { continue }
            values.append(value)
            if looksLikeURL(value) { hasLink = true }
        }
        for child in node.children {
            collectVisibleContent(in: child, values: &values, hasLink: &hasLink)
        }
    }

    private static func containsClass(_ className: String, in node: AXNodeSnapshot) -> Bool {
        node.domClasses.contains(className)
            || node.children.contains { containsClass(className, in: $0) }
    }

    private static func firstVisibleValue(inClass className: String, node: AXNodeSnapshot) -> String? {
        if node.domClasses.contains(className) { return visibleValues(in: node).first }
        return node.children.lazy.compactMap { firstVisibleValue(inClass: className, node: $0) }.first
    }

    private static func firstNode(inClass className: String, node: AXNodeSnapshot) -> AXNodeSnapshot? {
        if node.domClasses.contains(className) { return node }
        return node.children.lazy.compactMap { firstNode(inClass: className, node: $0) }.first
    }

    private static func visibleValues(in node: AXNodeSnapshot) -> [String] {
        var values: [String] = []
        var ignoredLink = false
        collectVisibleContent(in: node, values: &values, hasLink: &ignoredLink)
        return orderedUnique(values.map(normalize).filter { !$0.isEmpty })
    }

    private static func fallbackID(
        sender: ChatSender,
        kind: ChatContentKind,
        time: String?,
        content: String
    ) -> String {
        let canonical = [sender.rawValue, kind.rawValue, time ?? "", content].joined(separator: "|")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return "fallback-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<AX error ") ? "" : trimmed
    }

    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func looksLikeURL(_ value: String) -> Bool {
        value.range(of: #"https?://[^\s]+"#, options: .regularExpression) != nil
    }
}
