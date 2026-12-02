import Foundation

/// Repairs work records using exact message/boundary proofs, never a folder-wide name merge.
enum PDDConversationIdentityRecovery {
    static func currentThreadCapture(canonicalUID: String, after cursor: AutoReplyCursor,
                                     jobs: [AutoReplyJob], root: URL, covered: Set<String> = [],
                                     knownJobs: [AutoReplyJob] = []) throws -> AutoReplyCapture? {
        let store = PerUserChatStore(rootDirectory: root)
        let original = try store.loadAXFirst(uid: canonicalUID)
        var history = original
        let ids = Set(history.filter { $0.sender == .customer }.map(\.id))
        let proof = try PDDConversationIdentityStore(root: root).repairProof(uid: canonicalUID)
        guard !proof.isEmpty, proof.isSubset(of: ids),
              jobs.allSatisfy({ $0.capture.batch?.incomingHandoffKey == nil }) else { return nil }
        var timeline = try AutoReplyTimeline.make(messages: history)
        if !timeline.validatesPrefix(cursor) {
            guard let confirmed = try confirmedHistory(uid: canonicalUID, cursor: cursor, jobs: knownJobs, root: root),
                  let restored = restoreAnsweredTextOrder(in: history, from: confirmed, count: cursor.count) else { return nil }
            history = restored
            timeline = try AutoReplyTimeline.make(messages: history)
            guard timeline.validatesPrefix(cursor) else { return nil }
        }
        let targets = jobs.reduce(into: Set<String>()) {
            $0.formUnion($1.capture.batch?.customerMessageIDs ?? [])
            $0.formUnion($1.pendingSupplement?.batch?.customerMessageIDs ?? [])
        }
        let pending = targets.subtracting(covered)
        guard pending.isSubset(of: ids) else { return nil }
        // A later confirmed reply can advance the cursor past a still-unsent
        // job. Recover only its exact targets, not the entire older prefix.
        // Keep the validated cursor and sent receipts; neither proves that a
        // different pending target was delivered.
        let suffixIDs = Set(timeline.events.dropFirst(cursor.count).map(\.messageID))
        let eligible = suffixIDs.subtracting(timeline.lateHistoryIDs(in: suffixIDs, after: cursor))
            .union(pending).subtracting(covered)
        let events = timeline.events.filter { eligible.contains($0.messageID) }
        guard !events.isEmpty else { return nil }
        if history != original {
            guard try store.restoreAXFirstTextOrder(uid: canonicalUID, expected: original, restored: history) else { return nil }
            AutomationStepLog.record(root: root, uid: canonicalUID, step: "identity-recovery-answered-text-restored",
                detail: "Verified archived customer text against the saved answered cursor; cursor preserved")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let filtered = FrozenCustomerBatch(startCursor: cursor, endCursor: timeline.cursor, events: events,
            targetCustomerJSONL: try events.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n"))
        let captures = jobs.flatMap { [$0.capture] + ($0.pendingSupplement.map { [$0] } ?? []) }
        let images = captures.flatMap(\.imageAttachments).reduce(into: [String: AutoReplyImageAttachment]()) { $0[$1.messageID] = $1 }
        let videos = captures.flatMap(\.videoAttachments).reduce(into: [String: AutoReplyVideoAttachment]()) { $0[$1.messageID] = $1 }
        return .init(uid: canonicalUID, fullHistory: history, batch: filtered, customerCursor: timeline.cursor,
            unexpectedServiceMessageIDs: [],
            ocrDiagnostic: "身份恢复：使用当前已核对会话的完整上下文及全部未回复消息重新生成",
            imageAttachments: images.values.filter { filtered.customerMessageIDs.contains($0.messageID) }.sorted { $0.messageID < $1.messageID },
            videoAttachments: videos.values.filter { filtered.customerMessageIDs.contains($0.messageID) }.sorted { $0.messageID < $1.messageID },
            pendingVideoMessageIDs: Array(Set(captures.flatMap(\.pendingVideoMessageIDs)).intersection(filtered.customerMessageIDs)).sorted())
    }

    private static func confirmedHistory(uid: String, cursor: AutoReplyCursor,
                                         jobs: [AutoReplyJob], root: URL) throws -> [PDDChatMessage]? {
        guard cursor.count > 0 else { return nil }
        func isConfirmed(_ job: AutoReplyJob) -> Bool {
            job.uid == uid && job.capture.uid == uid && job.state == .completed && job.deliveryOutcome == .sent
                && job.confirmedServiceMessageID != nil && job.capture.batch?.endCursor == cursor
        }
        if let job = jobs.last(where: isConfirmed) { return job.capture.fullHistory }

        // A quiet customer's last answered turn can age out of the active snapshot.
        let directory = root.appendingPathComponent("archive/records", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        let records = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        let decoder = JSONDecoder()
        for record in records where record.pathExtension == "json" {
            guard let data = try? Data(contentsOf: record), let job = try? decoder.decode(AutoReplyJob.self, from: data),
                  isConfirmed(job) else { continue }
            return job.capture.fullHistory
        }
        return nil
    }

    private static func restoreAnsweredTextOrder(in history: [PDDChatMessage], from confirmed: [PDDChatMessage],
                                                 count: Int) -> [PDDChatMessage]? {
        let prior = Array(confirmed.lazy.filter { $0.sender == .customer }.prefix(count))
        let current = history.indices.filter { history[$0].sender == .customer }.prefix(count)
        guard prior.count == count, current.count == count else { return nil }
        var repaired = history
        for (index, previous) in zip(current, prior) {
            let message = history[index]
            guard message.id == previous.id, message.kind == previous.kind,
                  message.displayTime == previous.displayTime else { return nil }
            if message.content == previous.content { continue }
            guard message.kind.supportsAXTextFragmentReordering,
                  PDDMessageBodyText.sameAXTextFragments(message.content, previous.content) else { return nil }
            repaired[index] = .init(id: message.id, sender: .customer, content: previous.content,
                displayTime: message.displayTime, kind: message.kind, capturedAt: message.capturedAt)
        }
        return repaired
    }

    @discardableResult
    static func retireSupersededHandoffs(in state: inout AutoReplyPersistentState, root: URL, at date: Date) -> Bool {
        var changed = false
        for index in state.jobs.indices {
            let job = state.jobs[index]
            guard [.queued, .ready].contains(job.state), !job.sendWasInvoked,
                  let boundary = job.capture.batch?.incomingHandoffKey,
                  let proof = state.jobs.first(where: {
                      $0.id != job.id && $0.capture.batch?.incomingHandoffKey == boundary
                          && (($0.state == .completed && $0.deliveryOutcome == .sent)
                              || ($0.state == .failed && $0.lastError?.contains("转入会话已回复或转接边界已变化") == true))
                  }) else { continue }
            state.jobs[index].state = .failed
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].nextAttemptAt = nil
            state.jobs[index].durableAttemptOperationID = nil
            state.jobs[index].lastError = "同一平台转入事件已回复或已失效；重复身份任务已关闭，未发送"
            state.jobs[index].supplementCapturePending = false
            state.pendingCaptureRequests.removeAll {
                $0.uid == job.uid && ($0.sourceJobID == job.id || $0.baseCursor == job.capture.batch?.endCursor)
            }
            let detail = "job=\(job.id) proof_job=\(proof.id) boundary=\(boundary) not_sent=true"
            state.events.append(.init(id: UUID(), timestamp: date, uid: job.uid, kind: "identity-duplicate-handoff-closed", detail: detail))
            AutomationStepLog.record(root: root, uid: job.uid, step: "identity-duplicate-handoff-closed", detail: detail)
            changed = true
        }
        return changed
    }

    static func capture(_ source: AutoReplyCapture, canonicalUID: String, root: URL) throws -> AutoReplyCapture? {
        guard let original = source.batch else { return nil }
        let store = PerUserChatStore(rootDirectory: root)
        // Add only the proven target messages, never the old visitor folder's history.
        let targets = source.fullHistory.filter { original.customerMessageIDs.contains($0.id) }
        let history = try store.mergeAXFirst(uid: canonicalUID, messages: targets).history
        let timeline = try AutoReplyTimeline.make(messages: history)
        if let boundary = original.incomingHandoffKey {
            return .init(uid: canonicalUID, fullHistory: history,
                batch: .incomingHandoff(key: boundary, cursor: timeline.cursor), customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [])
        }
        let events = timeline.events.filter { original.customerMessageIDs.contains($0.messageID) }
        guard events.count == original.customerMessageIDs.count else { return nil }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let jsonl = try events.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n")
        return .init(uid: canonicalUID, fullHistory: history,
            batch: .init(startCursor: .empty, endCursor: timeline.cursor, events: events, targetCustomerJSONL: jsonl),
            customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [],
            imageAttachments: source.imageAttachments, videoAttachments: source.videoAttachments,
            pendingVideoMessageIDs: source.pendingVideoMessageIDs)
    }
}
