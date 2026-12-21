import XCTest
@testable import PDDAXReader

@MainActor
final class AutoReplySchedulerTests: XCTestCase {
    func testHostedGenerationFailureHandsOffWithoutFakingAnAnswer() async throws {
        try await assertHostedFailureHandsOff(code: "CODEX_FAILED")
    }

    func testUnrepairableHostedConflictHandsOffWithoutFakingAnAnswer() async throws {
        try await assertHostedFailureHandsOff(code: "MESSAGE_ID_CONFLICT")
    }

    private func assertHostedFailureHandsOff(code: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000123"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["question"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let generator = AlwaysFailingCodexGenerator(error: PinduoduoV2ClientError.jobFailed(code: code, message: "worker failed"))
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 })
        scheduler.start()
        defer { scheduler.stop() }
        for _ in 0..<60 {
            await scheduler.tick()
            if try store.load().transferTasks.first?.state == .completed { break }
            try await Task.sleep(for: .milliseconds(3))
        }
        let state = try store.load()
        XCTAssertEqual(driver.transferredUIDs, [uid])
        XCTAssertTrue(driver.sentTexts.isEmpty)
        XCTAssertEqual(state.transferTasks.map(\.state), [.completed])
        XCTAssertEqual(state.jobs.first?.deliveryOutcome, .notSent)
        XCTAssertEqual(state.answeredCursors[uid] ?? .empty, .empty)
    }

    func testRestartQueuesOnlyLatestUnansweredHostedFailureForHandoff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000123"
        let store = AutoReplyStore(rootDirectory: root)
        let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: root)
        var state = AutoReplyPersistentState.empty
        for sequence in 1...2 {
            let capture = try makeFrozenCapture(uid: uid, ids: Array(["first", "second"].prefix(sequence)), after: .empty)
            let job = AutoReplyJob(id: UUID(), uid: uid, sequence: sequence, state: .quarantined,
                capture: capture, reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
                retries: 1, nextAttemptAt: nil, lastError: "CODEX_FAILED")
            var record = try PinduoduoV2RequestBuilder(rootDirectory: root).freeze(localJobID: job.id, capture: capture)
            record.phase = .failed
            record.hostedJobID = "hosted-\(sequence)"
            record.lastErrorCode = "CODEX_FAILED"
            try outbox.save(record)
            state.jobs.append(job)
        }
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        for _ in 0..<2 {
            _ = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
            let persisted = try store.load()
            XCTAssertEqual(persisted.transferTasks.map(\.sourceJobID), [state.jobs[1].id])
            XCTAssertEqual(persisted.transferTasks.map(\.state), [.pending])
        }
        var interrupted = try store.load()
        interrupted.transferTasks[0].hostedHandoffStartedAt = Date()
        try store.save(interrupted)
        _ = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        let recovered = try store.load()
        XCTAssertEqual(recovered.transferTasks.map(\.id), interrupted.transferTasks.map(\.id))
        XCTAssertEqual(recovered.transferTasks.map(\.state), [.failed])
        XCTAssertTrue(recovered.events.contains { $0.kind == "transfer-verification-required" })
        XCTAssertTrue(driver.transferredUIDs.isEmpty)
    }

    func testHostedTerminalFailureIsNotSilentlySkippedOnRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = try makeFrozenCapture(uid: "customer", ids: ["question"], after: .empty)
        let job = AutoReplyJob(id: UUID(), uid: "customer", sequence: 1, state: .quarantined,
            capture: capture, reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 1, nextAttemptAt: nil, lastError: "MESSAGE_ID_CONFLICT")
        var state = AutoReplyPersistentState.empty; state.jobs = [job]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: root)
        var record = try PinduoduoV2RequestBuilder(rootDirectory: root).freeze(localJobID: job.id, capture: capture)
        record.phase = .failed; record.lastErrorCode = "MESSAGE_ID_CONFLICT"; try outbox.save(record)
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        XCTAssertEqual(scheduler.jobs.first?.state, .quarantined)
        XCTAssertEqual(scheduler.jobs.first?.lastError, "MESSAGE_ID_CONFLICT")
        XCTAssertEqual(try store.load().answeredCursors["customer"] ?? .empty, .empty)
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .notSent)
    }

    func testSubmissionRecoverySkipsOnlyVerifiedHistoryBehindAnsweredCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let history = try makeFrozenCapture(uid: uid, ids: ["old", "new"], after: .empty)
        let timeline = try AutoReplyTimeline.make(messages: history.fullHistory)
        var state = AutoReplyPersistentState.empty
        state.answeredCursors[uid] = try XCTUnwrap(timeline.prefixCursor(at: 1))
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        _ = try PerUserChatStore(rootDirectory: root).mergeAXFirst(uid: uid, messages: history.fullHistory)
        let receipts = CustomerMessageReceipts(root: root)
        try receipts.capture(history)
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        scheduler.start()
        defer { scheduler.stop() }
        await scheduler.tick()
        let saved = try store.load()
        XCTAssertEqual(saved.pendingCaptureRequests.map(\.uid), [uid])
        XCTAssertEqual(saved.events.last { $0.kind == "capture-submission-gap-recovered" }?.detail, "message_ids=new")
        XCTAssertEqual(try receipts.awaitingSubmission()[uid], ["old", "new"],
            "Cursor filtering must not fabricate submission, closure or delivery")
    }

    func testFreshReadyRepliesPrecedeEightRepeatedlyFailingCustomers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = AutoReplyPersistentState.empty
        for index in 0..<14 {
            let uid = "customer-\(index)"
            state.jobs.append(AutoReplyJob(id: UUID(), uid: uid, sequence: index + 1, state: .ready,
                capture: try makeFrozenCapture(uid: uid, ids: ["message-\(index)"], after: .empty),
                reply: "reply-\(index)", deliveryOutcome: index < 8 ? .notSent : nil,
                confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
                lastError: index < 8 ? "recipient mismatch" : nil, stageAttempt: index < 8 ? 3 : 0))
        }
        state.nextSequence = 14
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        scheduler.start()
        defer { scheduler.stop() }
        for _ in 0..<40 where driver.sendCallCount < 6 { await scheduler.tick() }
        XCTAssertEqual(driver.sentTexts, (8..<14).map { "reply-\($0)" })
        XCTAssertTrue(scheduler.jobs.prefix(8).allSatisfy { $0.state == .ready && $0.stageAttempt == 3 })
    }

    func testFiveFailedLookupsParkAndOneVerifiedObservationRearmsOnlyOnce() async throws {
        let uid = "PDD-NAME-parked"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]], now: { clock.value })
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = Array(repeating: .failedBeforeSend("recipient mismatch"), count: 10)
        for seconds in [100.0, 105, 120, 150, 210] {
            clock.value = Date(timeIntervalSince1970: seconds)
            await f.runTicks(12)
        }
        XCTAssertEqual(f.driver.sendCallCount, 5)
        XCTAssertNotNil(f.scheduler.jobs.first?.deliveryParkedAt)
        XCTAssertEqual(f.scheduler.answeredCursor(uid), .empty)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: false, freshVerifiedMessageIDs: ["A"])]
        f.scheduler.requestAXRefresh()
        await f.runTicks(4)
        XCTAssertNil(f.scheduler.jobs.first?.deliveryParkedAt)
        XCTAssertEqual(f.driver.sendCallCount, 5, "Reactivation preserves the cooldown")
        for seconds in [330.0, 335, 350, 380, 440, 561] {
            clock.value = Date(timeIntervalSince1970: seconds)
            await f.runTicks(12)
        }
        XCTAssertEqual(f.driver.sendCallCount, 10)
        XCTAssertNotNil(f.scheduler.jobs.first?.deliveryParkedAt)
    }

    func testReadyReplyPrecedesAnotherCustomersTailScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = AutoReplyJob(id: UUID(), uid: "ready", sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: "ready", ids: ["question"], after: .empty), reply: "ready answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var state = AutoReplyPersistentState.empty; state.jobs = [ready]; state.nextSequence = 1
        state.pendingCaptureRequests = [.init(uid: "another", kind: .tail, baseCursor: .empty)]
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: ["another": [["new message"]]])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        scheduler.start(); defer { scheduler.stop() }
        await scheduler.tick()
        XCTAssertEqual(driver.sentTexts, ["ready answer"])
        XCTAssertEqual(driver.captureCallCount, 0)
    }

    func testNewQuestionsNeverReplaceReadyTextAndKeepItsRetryCooldown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"; let first = try schedulingCapture(uid: uid, ids: ["A"], after: 0)
        let followup = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready, capture: first,
            reply: "old draft", deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: Date(timeIntervalSince1970: 130), lastError: "temporary location failure")
        source.pendingSupplement = followup
        try CustomerMessageReceipts(root: root).capture(first)
        try CustomerMessageReceipts(root: root).capture(followup)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:]); let generator = SchedulingGenerator()
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            now: { Date(timeIntervalSince1970: 100) })
        scheduler.start(); defer { scheduler.stop() }
        await scheduler.tick()
        for _ in 0..<100 where generator.captures.isEmpty { await Task.yield() }
        let capture = try XCTUnwrap(generator.captures.first)
        XCTAssertEqual(capture.batch?.customerMessageIDs, ["B"])
        XCTAssertEqual(capture.pendingReplyDrafts?.first?.text, "old draft")
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .notSent)
        XCTAssertEqual(scheduler.jobs.first?.state, .ready)
        XCTAssertEqual(scheduler.jobs.first?.reply, "old draft")
        XCTAssertNil(scheduler.jobs.first?.supersededByJobID)
        XCTAssertEqual(scheduler.jobs.first?.nextAttemptAt, Date(timeIntervalSince1970: 130))
        XCTAssertEqual(scheduler.answeredCursor(uid), .empty)
        XCTAssertEqual(driver.sendCallCount, 0)
        XCTAssertNil(scheduler.jobs.last?.deliveryNotBefore)
        XCTAssertTrue(try CustomerMessageReceipts(root: root).receipts(uid: uid).values.allSatisfy { $0.replySentAt == nil })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/records/\(source.id.uuidString).json").path))
    }

    func testReadyTextSendsImmediatelyWithoutWaitingForNewQuestionGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "original ready answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        source.pendingSupplement = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ControlledReplyGenerator(delayNanoseconds: 1_000_000_000)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }
        await scheduler.tick()
        XCTAssertEqual(driver.sentTexts, ["original ready answer"])
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .sent)
        XCTAssertEqual(scheduler.jobs.last?.capture.batch?.customerMessageIDs, ["B"])
        XCTAssertNil(scheduler.jobs.first?.supersededByJobID)
        XCTAssertFalse(try store.load().events.contains { $0.kind == "unsent-draft-superseded" })
    }

    func testGenerationRunsAheadOfMediaDeliveryButSendsRemainOrdered() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeVideoCapture(uid: uid, messageID: "video"), reply: "video answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0,
            nextAttemptAt: Date(timeIntervalSince1970: 130), lastError: nil)
        source.pendingSupplement = try schedulingCapture(uid: uid, ids: ["video", "B"], after: 1)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let driver = ControlledAutoReplyDriver(capturesByUID: [:]); let generator = SchedulingGenerator()
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store, now: { clock.value })
        scheduler.start(); defer { scheduler.stop() }
        for _ in 0..<20 {
            await scheduler.tick(); await Task.yield()
            if scheduler.jobs.last?.state == .ready { break }
        }
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["B"])
        XCTAssertEqual(scheduler.jobs.first?.state, .ready, "Media delivery must not be replaced")
        XCTAssertEqual(driver.sendCallCount, 0)
        clock.value = Date(timeIntervalSince1970: 131)
        for _ in 0..<12 {
            await scheduler.tick(); await Task.yield()
            if driver.sentTexts.count == 2 { break }
        }
        XCTAssertEqual(driver.sentTexts, ["video answer", "new answer"])
        XCTAssertEqual(driver.maximumConcurrentUICalls, 1)
    }

    func testCommittedAttemptCannotBeSupersededByNewDraft() async throws {
        for mayHaveSent in [true, false] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "possibly sent",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0,
            nextAttemptAt: Date(timeIntervalSince1970: 130), lastError: nil)
        source.pendingSupplement = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        try PDDTextDeliveryAttemptStore(root: root).save(.init(uid: uid, replySHA256: PDDTextDeliveryAttempt.hash(mayHaveSent ? "possibly sent" : "mismatched checkpoint"), stage: mayHaveSent ? .commitIntent : .prepared, updatedAt: Date()), id: source.id)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = SchedulingGenerator(); let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store, now: { Date(timeIntervalSince1970: 100) })
        scheduler.start(); defer { scheduler.stop() }; await scheduler.tick()
        for _ in 0..<100 where generator.captures.isEmpty { await Task.yield() }
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["B"])
        XCTAssertEqual(scheduler.jobs.first?.state, .ready)
        XCTAssertNil(scheduler.jobs.first?.deliveryOutcome)
        XCTAssertEqual(driver.sendCallCount, 0)
        }
    }

    func testDeclaredGenerationAndSingleUIWriteAreNotExecutionConflict() throws {
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .sending,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "A answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        source.sendWasInvoked = true
        var capture = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        capture.pendingReplyDrafts = [.init(jobID: source.id, messageIDs: ["A"], text: "A answer")]
        let next = AutoReplyJob(id: UUID(), uid: uid, sequence: 2, state: .generating, capture: capture, reply: nil,
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var state = AutoReplyPersistentState.empty; state.jobs = [source, next]
        state.repairOverlappingExecutions(at: Date())
        XCTAssertEqual(state.jobs.map(\.state), [.sending, .generating])
        XCTAssertFalse(state.events.contains { $0.kind == "execution-conflict-repaired" })
    }

    func testPendingDraftContextIsPresentInBothInitialAndContinuedPrompts() throws {
        var capture = try schedulingCapture(uid: "customer", ids: ["B"], after: 0)
        capture.pendingReplyDrafts = [.init(jobID: UUID(), messageIDs: ["A"], text: "I have sent the instructions")]
        let plan = try HistoryContinuation.plan(capture: capture, after: nil)
        for prompt in [try AutoReplyPromptBuilder.build(capture: capture), try AutoReplyPromptBuilder.buildContinuation(capture: capture, submission: plan)] {
            XCTAssertTrue(prompt.contains("<unconfirmed_reply_drafts>"))
            XCTAssertTrue(prompt.contains("不能当作客户已收到"))
            XCTAssertTrue(prompt.contains("I have sent the instructions"))
        }
        let decoded = try JSONDecoder().decode(AutoReplyCapture.self, from: JSONEncoder().encode(capture))
        XCTAssertEqual(decoded.pendingReplyDrafts, capture.pendingReplyDrafts)
    }

    func testFailedPreSendAvoidsTailScanUnlessNewMessagesNeedSubmission() async throws {
        for hasNewMessage in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let uid = "customer"
            let source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
                capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "answer",
                deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
            if hasNewMessage {
                try CustomerMessageReceipts(root: root).observe(uid: uid, messages: [
                    .init(id: "B", sender: .customer, content: "new question", displayTime: nil, kind: .text, capturedAt: Date())
                ], actionableIDs: ["B"])
            }
            var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
            let store = AutoReplyStore(rootDirectory: root); try store.save(state)
            let driver = ControlledAutoReplyDriver(capturesByUID: [:]); driver.deliveryResults = [.failedBeforeSend("recipient not yet verified")]
            let scheduler = try AutoReplyScheduler(driver: driver, generator: SchedulingGenerator(), store: store)
            scheduler.start(); await scheduler.tick(); scheduler.stop()
            XCTAssertEqual(try store.load().pendingCaptureRequests.contains { $0.kind == .tail }, hasNewMessage)
            XCTAssertEqual(scheduler.jobs.first?.state, .ready)
            XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .notSent)
        }
    }

    func testOneGenerationPerCustomerWhileEarlierDeliveryIsBlocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        let source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeVideoCapture(uid: uid, messageID: "video"), reply: "old media answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: .distantFuture, lastError: nil)
        let b = AutoReplyJob(id: UUID(), uid: uid, sequence: 2, state: .queued,
            capture: try schedulingCapture(uid: uid, ids: ["video", "B"], after: 1), reply: nil,
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        let c = AutoReplyJob(id: UUID(), uid: uid, sequence: 3, state: .queued,
            capture: try schedulingCapture(uid: uid, ids: ["video", "B", "C"], after: 2), reply: nil,
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var state = AutoReplyPersistentState.empty; state.jobs = [source, b, c]; state.nextSequence = 3
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = ControlledReplyGenerator(delayNanoseconds: 30_000_000)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 4, availableMemoryBytes: { 64 << 30 })
        scheduler.start(); defer { scheduler.stop() }
        for _ in 0..<100 {
            await scheduler.tick()
            if generator.targetIDs.count >= 2 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(generator.targetIDs, [["B"], ["C"]])
        XCTAssertEqual(generator.maximumConcurrentCalls, 1)
        XCTAssertEqual(driver.sendCallCount, 0)
    }

    func testGenerationAheadAndRealSendCheckpointRemainIndependentUntilStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        let source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeVideoCapture(uid: uid, messageID: "video"), reply: "media answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        let next = AutoReplyJob(id: UUID(), uid: uid, sequence: 2, state: .queued,
            capture: try schedulingCapture(uid: uid, ids: ["video", "B"], after: 1), reply: nil,
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var state = AutoReplyPersistentState.empty; state.jobs = [source, next]; state.nextSequence = 2
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.beforeSend = {
            XCTAssertEqual(try? store.load().jobs.map(\.state), [.sending, .generating])
        }
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000), store: store)
        scheduler.start(); await scheduler.tick()
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .sent)
        XCTAssertEqual(scheduler.jobs.last?.state, .generating)
        XCTAssertFalse(try store.load().events.contains { $0.kind == "execution-conflict-repaired" })
        scheduler.stop(); await scheduler.tick()
        XCTAssertEqual(driver.sendCallCount, 1)
        XCTAssertEqual(driver.maximumConcurrentUICalls, 1)
        XCTAssertEqual(scheduler.jobs.last?.state, .queued)
    }

    func testRestartPreservesReadyAnswerAndIndependentNewQuestion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "old unsent answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        source.pendingSupplement = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000), store: store)
        scheduler.setDeliveryEnabled(false); scheduler.start(); await scheduler.tick(); scheduler.stop()
        let restarted = try AutoReplyScheduler(driver: driver, generator: SchedulingGenerator(), store: store)
        XCTAssertEqual(restarted.jobs.first?.state, .ready)
        XCTAssertEqual(restarted.jobs.first?.reply, "old unsent answer")
        XCTAssertNil(restarted.jobs.first?.deliveryOutcome)
        XCTAssertNil(restarted.jobs.first?.supersededByJobID)
        XCTAssertEqual(restarted.jobs.last?.capture.batch?.customerMessageIDs, ["B"])
        XCTAssertEqual(restarted.answeredCursor(uid), .empty)
        XCTAssertEqual(driver.sendCallCount, 0)
    }

    func testIncomingHandoffIsNeverReplacedByAnOrdinaryDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        let handoff = AutoReplyCapture(uid: uid, fullHistory: [], batch: .incomingHandoff(key: "boundary", cursor: .empty), customerCursor: .empty, unexpectedServiceMessageIDs: [])
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready, capture: handoff, reply: "handoff acknowledgement",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: .distantFuture, lastError: nil)
        source.pendingSupplement = try schedulingCapture(uid: uid, ids: ["B"], after: 0)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = SchedulingGenerator()
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]), generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }; await scheduler.tick()
        for _ in 0..<100 where generator.captures.isEmpty { await Task.yield() }
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["B"])
        XCTAssertEqual(scheduler.jobs.first?.state, .ready)
        XCTAssertEqual(scheduler.jobs.first?.capture.batch?.incomingHandoffKey, "boundary")
    }

    func testQueuedTextFollowupVideoKeepsExistingEvidenceGate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .queued,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: nil,
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var followup = try schedulingCapture(uid: uid, ids: ["A", "video"], after: 1)
        followup.pendingVideoMessageIDs = ["video"]
        source.pendingSupplement = followup
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = SchedulingGenerator()
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]), generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }; await scheduler.tick()
        for _ in 0..<100 where generator.captures.isEmpty { await Task.yield() }
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["A"])
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.first?.expectedMessageIDs, ["video"])
        XCTAssertFalse(generator.captures.contains { $0.batch?.customerMessageIDs.contains("video") == true })
    }

    func testLegacySchedulingCheckpointDecodesWithoutNewDraftFields() throws {
        let job = AutoReplyJob(id: UUID(), uid: "customer", sequence: 1, state: .ready,
            capture: try schedulingCapture(uid: "customer", ids: ["A"], after: 0), reply: "answer",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
        json.removeValue(forKey: "deliveryNotBefore"); json.removeValue(forKey: "supersededByJobID")
        var capture = try XCTUnwrap(json["capture"] as? [String: Any]); capture.removeValue(forKey: "pendingReplyDrafts"); json["capture"] = capture
        let decoded = try JSONDecoder().decode(AutoReplyJob.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded, job)
    }

    func testOldUncertainHistoryIsNotInjectedAfterANewerConfirmedReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        let old = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "old ambiguous draft",
            deliveryOutcome: .uncertain, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        let sent = AutoReplyJob(id: UUID(), uid: uid, sequence: 2, state: .completed,
            capture: try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1), reply: "confirmed later answer",
            deliveryOutcome: .sent, confirmedServiceMessageID: "service-B", retries: 0, nextAttemptAt: nil, lastError: nil)
        let next = AutoReplyJob(id: UUID(), uid: uid, sequence: 3, state: .queued,
            capture: try schedulingCapture(uid: uid, ids: ["A", "B", "C"], after: 2), reply: nil,
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        var state = AutoReplyPersistentState.empty; state.jobs = [old, sent, next]; state.nextSequence = 3
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = SchedulingGenerator()
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]), generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }; await scheduler.tick()
        for _ in 0..<100 where generator.captures.isEmpty { await Task.yield() }
        XCTAssertNil(generator.captures.first?.pendingReplyDrafts)
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["C"])
    }

    func testTransferDraftRemainsIntactWhileNewQuestionGenerates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try schedulingCapture(uid: uid, ids: ["A"], after: 0), reply: "transfer acknowledgement",
            deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: .distantFuture, lastError: nil)
        source.replyAction = .replyThenTransfer; source.transferReason = .customerExplicitlyRequestedHuman
        source.pendingSupplement = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        var state = AutoReplyPersistentState.empty; state.jobs = [source]; state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = SchedulingGenerator()
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]), generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }; await scheduler.tick()
        for _ in 0..<100 where generator.captures.isEmpty { await Task.yield() }
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["B"])
        XCTAssertEqual(scheduler.jobs.first?.replyAction, .replyThenTransfer)
        XCTAssertNil(scheduler.jobs.first?.supersededByJobID)
        XCTAssertEqual(scheduler.jobs.first?.state, .ready)
    }

    func testRestartReleasesAnsweredVideoRetryAndQueuesOnlyTheUnsentGreeting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let video = try makeVideoCapture(uid: uid, messageID: "old-video")
        let history = video.fullHistory + [PDDChatMessage(id: "new-hi", sender: .customer,
            content: "hi", displayTime: nil, kind: .text, capturedAt: Date(timeIntervalSince1970: 3))]
        let timeline = try AutoReplyTimeline.make(messages: history)
        let joined = AutoReplyCapture(uid: uid, fullHistory: history,
            batch: try timeline.freeze(after: .empty), customerCursor: timeline.cursor,
            unexpectedServiceMessageIDs: [], pendingVideoMessageIDs: ["old-video"])
        let receipts = CustomerMessageReceipts(root: root)
        try receipts.capture(joined)
        try receipts.replied(video)
        var state = AutoReplyPersistentState.empty
        state.answeredCursors[uid] = joined.customerCursor
        state.pendingVideoBatches = [.init(uid: uid, capture: joined, expectedMessageIDs: ["old-video"])]
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ControlledReplyGenerator(delayNanoseconds: 1_000_000_000)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        XCTAssertTrue(scheduler.pendingVideoBatchesSnapshot.isEmpty)
        XCTAssertEqual(scheduler.jobs.count, 1)
        XCTAssertEqual(scheduler.jobs[0].capture.batch?.customerMessageIDs, ["new-hi"])
        XCTAssertTrue(scheduler.jobs[0].capture.pendingVideoMessageIDs.isEmpty)
        XCTAssertEqual(driver.sendCallCount, 0, "Stopped startup recovery must not send")
        XCTAssertNil(try receipts.receipts(uid: uid)["new-hi"]?.replySentAt)
        // A second restart must preserve the same queued job, without another video turn.
        let restarted = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        XCTAssertEqual(restarted.jobs.map(\.id), scheduler.jobs.map(\.id))
        restarted.start(); defer { restarted.stop() }
        await restarted.tick()
        for _ in 0..<100 where generator.targetIDs.isEmpty { await Task.yield() }
        XCTAssertEqual(generator.targetIDs, [["new-hi"]])
    }

    func testRetryEventBeforeCaptureKeepsVideoPendingUntilEvidenceArrives() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1"]
        await f.scheduler.receiveVideoTransferEvent(.init(uid: uid, messageID: "video-1",
            phase: .waitingForRetry, diagnostic: "previewUnavailable retry_in=180s"))
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)
        XCTAssertEqual(f.scheduler.pendingVideoBatchesSnapshot.count, 1)
        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        XCTAssertEqual(f.driver.sendCallCount, 0)
        XCTAssertNil(try CustomerMessageReceipts(root: f.root).receipts(uid: uid)["video-1"]?.replySentAt)
        XCTAssertTrue(try AutoReplyStore(rootDirectory: f.root).load().deferredVideoTransferEvents.isEmpty)
        await f.scheduler.receiveVideoTransferEvent(.init(uid: uid, messageID: "video-1",
            phase: .readyForGeneration, attachment: videoAttachment(messageID: "video-1"), recovered: true))
        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(f.scheduler.jobs[0].videoAttachments.map(\.messageID), ["video-1"])
    }

    func testRestartStopsRestoredVideoWaitWhenProductQuestionWasAlreadySent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let capture = try makeVideoCapture(uid: uid, messageID: "video-1")
        let receipts = CustomerMessageReceipts(root: root)
        try receipts.capture(capture)
        try receipts.replied(capture)
        let originalSentAt = try receipts.receipts(uid: uid)["video-1"]?.replySentAt
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        let job = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .failed,
            capture: capture, reply: PDDVideoFallbackRecovery.reply, deliveryOutcome: .sent,
            confirmedServiceMessageID: "fallback-service", retries: 0, nextAttemptAt: nil, lastError: nil)
        state.jobs = [job]
        state.pendingVideoBatches = [.init(uid: uid, capture: capture, expectedMessageIDs: ["video-1"])]
        state.answeredCursors[uid] = capture.customerCursor
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let transferStore = PDDDurableVideoTransferStore(url: root.appendingPathComponent("videos/transfer-state.json"))
        let key = PDDVideoTransferKey(uid: uid, messageID: "video-1")
        _ = try await transferStore.begin(key: key, uid: uid, messageID: "video-1")
        try await transferStore.scheduleRetry(key: key, category: .previewUnavailable, nextAttemptAt: Date())
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        XCTAssertTrue(scheduler.pendingVideoBatchesSnapshot.isEmpty)
        XCTAssertEqual(scheduler.jobs[0].state, .completed)
        XCTAssertEqual(scheduler.jobs[0].deliveryOutcome, .sent)
        XCTAssertEqual(scheduler.jobs[0].confirmedServiceMessageID, "fallback-service")
        let repaired = try XCTUnwrap(receipts.receipts(uid: uid)["video-1"])
        XCTAssertEqual(repaired.replySentAt, originalSentAt)
        XCTAssertEqual(repaired.videoFallbackSentAt, originalSentAt)
        XCTAssertEqual(driver.sendCallCount, 0)
        let restarted = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        XCTAssertTrue(restarted.pendingVideoBatchesSnapshot.isEmpty)
        XCTAssertEqual(restarted.jobs.count, 1)
        XCTAssertEqual(driver.sendCallCount, 0)
    }

    func testConfirmedReplyUnderOldMaskedNameIsNotReplayedForCanonicalCustomer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "canonical"
        let prior = try makeFrozenCapture(uid: "masked-alias", ids: ["old-message"], after: .empty)
        let service = PDDChatMessage(id: "confirmed-reply", sender: .service, content: "already sent", displayTime: nil, kind: .text, capturedAt: Date())
        let currentHistory = prior.fullHistory + [service]
        let timeline = try AutoReplyTimeline.make(messages: currentHistory)
        let capture = AutoReplyCapture(uid: uid, fullHistory: currentHistory, batch: try timeline.freeze(after: .empty),
            customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [])
        let store = AutoReplyStore(rootDirectory: root)
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [AutoReplyJob(id: UUID(), uid: "masked-alias", sequence: 1, state: .completed,
            capture: prior, reply: "already sent", deliveryOutcome: .sent, confirmedServiceMessageID: "ax-send-synthetic-receipt",
            retries: 0, nextAttemptAt: nil, lastError: nil)]
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.captureOverridesByUID[uid] = capture
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        defer { scheduler.stop() }
        scheduler.start()
        for _ in 0..<10 { await scheduler.tick() }
        XCTAssertEqual(scheduler.jobs.count, 1)
        XCTAssertTrue(generator.targetIDs.isEmpty)
        XCTAssertEqual(driver.sendCallCount, 0)
        XCTAssertEqual(scheduler.answeredCursor(uid), timeline.cursor)
    }

    func testDiscoveryTimeoutHandoffUsesTransferWithoutSendingAndRespectsDryRun() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [:], now: { clock.value })
        let candidate = PDDDiscoveryTimeoutHandoff(taskID: UUID(), uid: "GZC-000001")
        f.driver.timeoutDiscoveryCandidate = candidate
        f.scheduler.setDeliveryEnabled(false)

        await f.runTicks(1)
        XCTAssertTrue(f.driver.timeoutDiscoveryTransfers.isEmpty)
        f.scheduler.setDeliveryEnabled(true)
        f.scheduler.requestAXRefresh()
        await f.runTicks(2)

        XCTAssertEqual(f.driver.timeoutDiscoveryTransfers, [candidate])
        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        XCTAssertEqual(f.driver.sendCallCount, 0)
        XCTAssertTrue(f.generator.targetIDs.isEmpty)
    }

    func testDiscoveryTimeoutRestartsBeforeAndAfterSubmissionWithoutSecondClick() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let store = AutoReplyStore(rootDirectory: root)
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        let candidate = PDDDiscoveryTimeoutHandoff(taskID: UUID(), uid: "GZC-000001",
            locator: .init(domIdentifier: "conversation-1", nickname: "客户***"))
        func scheduler(_ driver: ControlledAutoReplyDriver) throws -> AutoReplyScheduler {
            try AutoReplyScheduler(driver: driver, generator: generator, store: store,
                configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        }
        let initialDriver = ControlledAutoReplyDriver(capturesByUID: [:])
        initialDriver.timeoutDiscoveryCandidate = candidate
        let initial = try scheduler(initialDriver)
        initial.start()
        await initial.tick()
        XCTAssertEqual(try store.load().transferTasks.first?.discoveryTimeout, candidate)
        XCTAssertTrue(initialDriver.timeoutDiscoveryTransfers.isEmpty)
        initial.stop()

        let submitter = ControlledAutoReplyDriver(capturesByUID: [:])
        submitter.timeoutDiscoverySubmission = .init(recipient: "客服乙", recipientIndex: 1,
            priorNotices: [:], submittedAt: clock.value, allowsTimestampConfirmation: true)
        let resumed = try scheduler(submitter)
        resumed.start()
        for _ in 0..<6 { await resumed.tick() }
        XCTAssertEqual(submitter.timeoutDiscoveryTransfers, [candidate])
        XCTAssertEqual(try store.load().transferTasks.first?.submission, submitter.timeoutDiscoverySubmission)
        resumed.stop()

        let verifier = ControlledAutoReplyDriver(capturesByUID: [:])
        verifier.timeoutDiscoveryCandidate = candidate
        let restored = try scheduler(verifier)
        restored.start()
        defer { restored.stop() }
        for offset in [2.0, 5.0, 10.0] {
            clock.value = Date(timeIntervalSince1970: 100 + offset)
            for _ in 0..<6 { await restored.tick() }
        }
        XCTAssertEqual(verifier.timeoutVerificationAttempts, [candidate, candidate, candidate])
        XCTAssertTrue(verifier.timeoutDiscoveryTransfers.isEmpty)
        XCTAssertEqual(try store.load().transferTasks.count, 1)
        XCTAssertTrue(restored.captureTimeoutNeedsReview)
        XCTAssertTrue(generator.targetIDs.isEmpty)
    }

    func testConfirmedTimeoutReleasesDiscoveryTriggerAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutoReplyStore(rootDirectory: root)
        let candidate = PDDDiscoveryTimeoutHandoff(taskID: UUID(), uid: "GZC-000001")
        var state = AutoReplyPersistentState.empty
        state.transferTasks = [.init(id: UUID(), sourceJobID: nil, uid: candidate.uid,
            revision: try .init(digest: String(repeating: "a", count: 64), ordinal: 1),
            reason: .none, state: .completed, createdAt: .distantPast,
            submission: .init(recipient: "客服乙", recipientIndex: 1, priorNotices: [:], submittedAt: .distantPast),
            discoveryTimeout: candidate)]
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store, configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 })
        scheduler.start()
        defer { scheduler.stop() }
        for _ in 0..<8 { await scheduler.tick() }
        XCTAssertEqual(driver.releasedTimeoutTriggers, [candidate])
        XCTAssertEqual(try store.load().transferTasks.first?.discoveryTimeoutReleased, true)
        XCTAssertTrue(driver.timeoutDiscoveryTransfers.isEmpty)
    }

    func testOfficialEscalationSurvivesRestartAndDoesNotSubmitTwice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let store = AutoReplyStore(rootDirectory: root)
        let escalation = PDDOfficialEscalation(account: "客服甲", conversationID: nil,
            nickname: "平台客服协助真***中", noticeID: "middlePanel_list_1796023029000")
        let discovery = AutoReplyDiscovery(uid: escalation.uid, hasUnreadEvidence: false,
            officialEscalation: escalation)
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)

        let initialDriver = ControlledAutoReplyDriver(capturesByUID: [:])
        initialDriver.discoveries = [discovery, discovery]
        let initial = try AutoReplyScheduler(driver: initialDriver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        initial.setDeliveryEnabled(false)
        initial.start()
        for _ in 0..<8 { await initial.tick() }
        XCTAssertEqual(try store.load().transferTasks.count, 1)
        XCTAssertEqual(initialDriver.officialTransferAttempts, [])
        initial.stop()

        let activeDriver = ControlledAutoReplyDriver(capturesByUID: [:])
        activeDriver.replyThenTransferSubmission = .init(recipient: "客服乙", recipientIndex: 1,
            priorNotices: [:], submittedAt: clock.value)
        let active = try AutoReplyScheduler(driver: activeDriver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        active.start()
        for _ in 0..<8 { await active.tick() }
        XCTAssertEqual(activeDriver.officialTransferAttempts, [escalation])
        XCTAssertNotNil(try store.load().transferTasks.first?.submission)
        active.stop()

        let restoredDriver = ControlledAutoReplyDriver(capturesByUID: [:])
        let later = PDDOfficialEscalation(account: escalation.account, conversationID: nil,
            nickname: escalation.nickname, noticeID: "middlePanel_list_1796023029001")
        restoredDriver.discoveries = [discovery, .init(uid: later.uid, hasUnreadEvidence: false,
            officialEscalation: later)]
        let restored = try AutoReplyScheduler(driver: restoredDriver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        restored.start()
        defer { restored.stop() }
        for offset in [2.0, 5.0, 10.0] {
            clock.value = Date(timeIntervalSince1970: 100 + offset)
            for _ in 0..<8 { await restored.tick() }
        }
        let records = try store.load().transferTasks
        XCTAssertEqual(records.count, 2)
        XCTAssertNotNil(records.first?.verificationRequiredAt)
        XCTAssertEqual(restoredDriver.verifiedOfficialAttempts, [escalation, escalation, escalation])
        XCTAssertTrue(restoredDriver.officialTransferAttempts.isEmpty)
        XCTAssertTrue(restored.jobs.isEmpty)
        XCTAssertTrue(generator.targetIDs.isEmpty)
    }

    func testOfficialEscalationTransfersNewNoticeAfterPriorConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let store = AutoReplyStore(rootDirectory: root)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.replyThenTransferSubmission = .init(recipient: "客服乙", recipientIndex: 1,
            priorNotices: [:], submittedAt: clock.value)
        driver.officialTransferResult = .confirmed(agentLabel: "客服乙")
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        let first = PDDOfficialEscalation(account: "客服甲", conversationID: "official-1",
            nickname: "平台客服协助真***中", noticeID: "middlePanel_list_1796023029000")
        let second = PDDOfficialEscalation(account: first.account, conversationID: first.conversationID,
            nickname: first.nickname, noticeID: "middlePanel_list_1796023029001")
        func discovery(_ escalation: PDDOfficialEscalation) -> AutoReplyDiscovery {
            .init(uid: escalation.uid, hasUnreadEvidence: false, officialEscalation: escalation)
        }
        scheduler.start()
        defer { scheduler.stop() }

        driver.discoveries = [discovery(first)]
        for _ in 0..<8 { await scheduler.tick() }
        driver.discoveries = [discovery(first), discovery(second)]
        clock.value = clock.value.addingTimeInterval(5)
        scheduler.requestAXRefresh()
        for _ in 0..<12 { await scheduler.tick() }

        XCTAssertEqual(driver.officialTransferAttempts, [first, second])
        XCTAssertEqual(try store.load().transferTasks.map(\.state), [.completed, .completed])
        XCTAssertTrue(generator.targetIDs.isEmpty)
    }

    func testAbsentCustomerReplyParksAtTenMinutesWithoutBeingMarkedSent() async throws {
        let f = try CustomerAbsenceFixture()
        defer { f.scheduler.stop(); f.clean() }
        await f.discover(at: 100)
        XCTAssertEqual(f.scheduler.jobs[0].customerMissingSince, Date(timeIntervalSince1970: 100))
        await f.discover(at: 699)
        XCTAssertEqual(f.scheduler.jobs[0].state, .ready)
        await f.discover(at: 700)
        XCTAssertEqual(f.scheduler.jobs[0].state, .ready)
        XCTAssertEqual(f.scheduler.jobs[0].deliveryOutcome, .notSent)
        XCTAssertNotNil(f.scheduler.jobs[0].absenceParkedAt)
        XCTAssertEqual(f.scheduler.answeredCursor(f.uid), .empty)
        XCTAssertEqual(f.scheduler.jobs[1].state, .ready, "Another customer must remain untouched")
        XCTAssertEqual(f.driver.sendCallCount, 0)
        let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: f.root, uid: f.uid)
        XCTAssertFalse(closed.contains("old-message"))
        let log = try String(contentsOf: f.root.appendingPathComponent("logs/automation-steps.jsonl"))
        XCTAssertTrue(log.contains("reply-parked-customer-absent"))
    }

    func testPendingCaptureParksAfterTenMinutesOfVerifiedAbsenceAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = PDDConversationLocator(nickname: "gone***")
        let uid = PDDConversationKey.make(locator: locator)
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let store = AutoReplyStore(rootDirectory: root)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        driver.visibleLocators = [.init(nickname: "other***")]
        var state = AutoReplyPersistentState.empty
        state.conversationLocatorsByUID[uid] = locator
        var request = AutoReplyCaptureRequest(uid: uid, kind: .ordinary, baseCursor: .empty, nextAttemptAt: .distantFuture)
        request.verifiedMessageIDs = ["old"]
        state.pendingCaptureRequests = [request]
        try store.save(state)

        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store, now: { clock.value })
        scheduler.setDeliveryEnabled(false)
        scheduler.start()
        await scheduler.tick()
        XCTAssertEqual(try store.load().pendingCaptureRequests.first?.customerMissingSince, clock.value)
        clock.value = Date(timeIntervalSince1970: 400)
        driver.visibleLocators = nil
        scheduler.requestAXRefresh()
        await scheduler.tick()
        XCTAssertNil(try store.load().pendingCaptureRequests.first?.customerMissingSince)

        let absentSince = Date(timeIntervalSince1970: 500)
        clock.value = absentSince
        driver.visibleLocators = [.init(nickname: "other***")]
        scheduler.requestAXRefresh()
        await scheduler.tick()
        clock.value = absentSince.addingTimeInterval(599)
        scheduler.requestAXRefresh()
        await scheduler.tick()
        XCTAssertEqual(try store.load().pendingCaptureRequests.map(\.id), [request.id])
        scheduler.stop()

        clock.value = absentSince.addingTimeInterval(600)
        let restarted = try AutoReplyScheduler(driver: driver, generator: generator, store: store, now: { clock.value })
        defer { restarted.stop() }
        restarted.setDeliveryEnabled(false)
        restarted.start()
        await restarted.tick()

        XCTAssertNotNil(try store.load().pendingCaptureRequests.first?.absenceParkedAt)
        XCTAssertEqual(try store.load().pendingCaptureRequests.first?.id, request.id)
        let omitted = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: root, uid: uid)
        XCTAssertTrue(omitted.isEmpty)
        XCTAssertTrue(restarted.jobs.isEmpty)
        XCTAssertTrue(generator.targetIDs.isEmpty)
    }

    func testVisibleCustomerReplyDoesNotExpireWhenAnotherChatIsSelected() async throws {
        let f = try CustomerAbsenceFixture()
        defer { f.scheduler.stop(); f.clean() }
        f.driver.visibleLocators = [f.locator, f.otherLocator]
        f.driver.discoveries = [.init(uid: f.otherUID, hasUnreadEvidence: false)]
        await f.discover(at: 100)
        await f.discover(at: 5000)
        XCTAssertNil(f.scheduler.jobs[0].customerMissingSince)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
        XCTAssertEqual(f.scheduler.jobs[0].state, .ready)
    }

    func testChangedMaskedNameCannotExpireCustomerOrKeepExpiredTimerBlockingWork() async throws {
        let f = try CustomerAbsenceFixture(nickname: "A**f")
        defer { f.scheduler.stop(); f.clean() }
        await f.discover(at: 100)
        XCTAssertNotNil(f.scheduler.jobs[0].customerMissingSince)
        f.driver.visibleLocators = [.init(nickname: "A***")]
        await f.discover(at: 700)
        XCTAssertNil(f.scheduler.jobs[0].customerMissingSince)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
        XCTAssertEqual(f.scheduler.jobs[0].state, .ready)
        f.driver.visibleLocators = [.init(nickname: "游客")]
        await f.discover(at: 5000)
        XCTAssertNil(f.scheduler.jobs[0].customerMissingSince)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
    }

    func testUnreadableListInterruptsContinuousAbsenceAndAllowsRetry() async throws {
        let f = try CustomerAbsenceFixture()
        defer { f.scheduler.stop(); f.clean() }
        await f.discover(at: 100)
        f.driver.visibleLocators = nil
        await f.discover(at: 700)
        XCTAssertNil(f.scheduler.jobs[0].customerMissingSince)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
        f.driver.visibleLocators = [f.otherLocator]
        await f.discover(at: 800)
        await f.discover(at: 1399)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
        await f.discover(at: 1400)
        XCTAssertNotNil(f.scheduler.jobs[0].absenceParkedAt)
    }

    func testParkedGenerationReleasesCapacityForAnotherCustomer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = PDDConversationLocator(nickname: "gone***")
        let here = PDDConversationLocator(nickname: "here***")
        let uid = PDDConversationKey.make(locator: gone)
        let healthyUID = PDDConversationKey.make(locator: here)
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.conversationLocatorsByUID = [uid: gone, healthyUID: here]
        for (position, customer) in [uid, healthyUID].enumerated() {
            state.jobs.append(AutoReplyJob(id: UUID(), uid: customer, sequence: position + 1, state: .queued,
                capture: try makeFrozenCapture(uid: customer, ids: ["question-\(position)"], after: .empty), reply: nil,
                deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil))
        }
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.visibleLocators = [here]
        let scheduler = try AutoReplyScheduler(driver: driver, generator: AbsenceHangingGenerator(uid: uid), store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 },
            generationTimeout: .seconds(30), now: { clock.value })
        defer { scheduler.stop() }
        scheduler.setDeliveryEnabled(false)
        scheduler.start()
        await scheduler.tick()
        clock.value = Date(timeIntervalSince1970: 700)
        scheduler.requestAXRefresh()
        await scheduler.tick()
        XCTAssertNotNil(scheduler.jobs[0].absenceParkedAt)
        scheduler.setDeliveryEnabled(true)
        for _ in 0..<40 {
            await scheduler.tick()
            if scheduler.jobs[1].deliveryOutcome == .sent { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(scheduler.jobs[1].deliveryOutcome, .sent)
        XCTAssertEqual(driver.sentTexts, ["healthy reply"])
    }

    func testCustomerReappearingResetsContinuousAbsenceTimer() async throws {
        let f = try CustomerAbsenceFixture()
        defer { f.scheduler.stop(); f.clean() }
        await f.discover(at: 100)
        f.driver.visibleLocators = [f.locator]
        await f.discover(at: 500)
        XCTAssertNil(f.scheduler.jobs[0].customerMissingSince)
        f.driver.visibleLocators = []
        await f.discover(at: 600)
        await f.discover(at: 1199)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
        await f.discover(at: 1200)
        XCTAssertNotNil(f.scheduler.jobs[0].absenceParkedAt)
    }

    func testUnknownConversationListCannotExpireCustomers() async throws {
        let f = try CustomerAbsenceFixture()
        defer { f.scheduler.stop(); f.clean() }
        f.driver.visibleLocators = nil
        await f.discover(at: 100)
        await f.discover(at: 5000)
        XCTAssertNil(f.scheduler.jobs[0].customerMissingSince)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
    }

    func testAbsenceTimerSurvivesRestartAndRetainsOCROriginalAndAlias() async throws {
        let f = try CustomerAbsenceFixture(messageID: "ocr-provisional-old")
        defer { f.scheduler.stop(); f.clean() }
        await f.discover(at: 100)
        f.scheduler.stop()
        var state = try f.store.load()
        state.provisionalReceiptsByUID[f.uid] = [.init(provisionalMessageID: "ocr-provisional-old",
            normalizedContent: "old message", firstObservedAt: f.clock.value, answered: false,
            absorbedAXMessageID: "middlePanel_list_actual")]
        try f.store.save(state)
        f.clock.value = Date(timeIntervalSince1970: 700)
        let restarted = try AutoReplyScheduler(driver: f.driver, generator: f.generator, store: f.store,
            now: { f.clock.value })
        defer { restarted.stop() }
        restarted.setDeliveryEnabled(false)
        restarted.start()
        await restarted.tick()
        XCTAssertNotNil(restarted.jobs[0].absenceParkedAt)
        let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: f.root, uid: f.uid)
        XCTAssertFalse(closed.contains("ocr-provisional-old"))
        XCTAssertFalse(closed.contains("middlePanel_list_actual"))
        XCTAssertEqual(try f.store.load().provisionalReceiptsByUID[f.uid]?.first?.answered, false)
    }

    func testVerifiedReturnReactivatesParkedReply() async throws {
        let f = try CustomerAbsenceFixture()
        defer { f.scheduler.stop(); f.clean() }
        await f.discover(at: 100)
        await f.discover(at: 700)
        XCTAssertNotNil(f.scheduler.jobs[0].absenceParkedAt)
        f.driver.visibleLocators = [f.locator, f.otherLocator]
        f.driver.discoveries = [.init(uid: f.uid, hasUnreadEvidence: false, freshVerifiedMessageIDs: ["old-message"])]
        await f.discover(at: 701)
        XCTAssertNil(f.scheduler.jobs[0].absenceParkedAt)
        f.scheduler.setDeliveryEnabled(true)
        for _ in 0..<30 {
            await f.scheduler.tick()
            if f.scheduler.jobs[0].deliveryOutcome == .sent { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(f.driver.sentTexts.contains("old generated reply"))
        XCTAssertEqual(f.scheduler.jobs[0].deliveryOutcome, .sent)
    }

    func testHungGenerationReleasesOnlySlotSoOtherCustomerCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutoReplyStore(rootDirectory: root)
        var state = AutoReplyPersistentState.empty
        for (offset, uid) in ["hung", "healthy"].enumerated() {
            state.jobs.append(AutoReplyJob(id: UUID(), uid: uid, sequence: offset + 1, state: .queued,
                capture: try makeFrozenCapture(uid: uid, ids: [uid], after: .empty), reply: nil,
                deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil))
        }
        state.nextSequence = 2
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: IsolationFaultGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 },
            generationTimeout: .milliseconds(25))
        scheduler.start()
        for _ in 0..<100 {
            await scheduler.tick()
            if scheduler.jobs.contains(where: { $0.uid == "healthy" && $0.deliveryOutcome == .sent }) { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(scheduler.jobs.contains { $0.uid == "healthy" && $0.deliveryOutcome == .sent })
        XCTAssertEqual(scheduler.jobs.first?.retries, 1)
        XCTAssertTrue(scheduler.isRunning)
        scheduler.stop()
        XCTAssertEqual(scheduler.liveGenerationCount, 0)
    }

    func testInvalidReadyJobCannotOccupyDeliveryLaneForever() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutoReplyStore(rootDirectory: root)
        var state = AutoReplyPersistentState.empty
        for (offset, uid) in ["invalid", "healthy"].enumerated() {
            state.jobs.append(AutoReplyJob(id: UUID(), uid: uid, sequence: offset + 1, state: .ready,
                capture: try makeFrozenCapture(uid: uid, ids: [uid], after: .empty),
                reply: offset == 0 ? nil : "healthy reply", deliveryOutcome: nil,
                confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil))
        }
        state.nextSequence = 2
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        scheduler.start()
        for _ in 0..<8 where driver.sendCallCount == 0 { await scheduler.tick() }
        XCTAssertEqual(driver.sentTexts, ["healthy reply"])
        XCTAssertEqual(scheduler.jobs[0].state, .failed)
        XCTAssertEqual(scheduler.jobs[1].deliveryOutcome, .sent)
        scheduler.stop()
    }

    func testFailedSendBacklogCannotStarveNewCustomerDiscoveryAndCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = AutoReplyPersistentState.empty
        for sequence in 1...12 {
            let uid = "broken-\(sequence)"
            state.jobs.append(AutoReplyJob(id: UUID(), uid: uid, sequence: sequence, state: .ready,
                capture: try makeFrozenCapture(uid: uid, ids: [uid], after: .empty), reply: "reply",
                deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil))
        }
        state.nextSequence = 12
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: ["new-customer": [["new-question"]]])
        driver.deliveryResults = Array(repeating: .failedBeforeSend("AX unavailable"), count: 12)
        driver.discoveries = [.init(uid: "new-customer", hasUnreadEvidence: true)]
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        scheduler.start()
        for _ in 0..<8 { await scheduler.tick() }
        XCTAssertGreaterThanOrEqual(driver.discoverCallCount, 1)
        XCTAssertTrue(scheduler.jobs.contains { $0.uid == "new-customer" })
        XCTAssertTrue(scheduler.isRunning)
        scheduler.stop()
    }

    func testDeferredCaptureSurvivesSelectingAnotherCustomersRequestAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        var state = AutoReplyPersistentState.empty
        state.pendingCaptureRequests = [
            .init(uid: "delayed", kind: .ordinary, baseCursor: .empty, nextAttemptAt: Date(timeIntervalSince1970: 115)),
            .init(uid: "healthy", kind: .ordinary, baseCursor: .empty)]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: ["healthy": [["healthy"]], "delayed": [["delayed"]]])
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store, now: { clock.value })
        scheduler.start()
        await scheduler.tick()
        XCTAssertEqual(driver.captureCallCountByUID["healthy"], 1)
        XCTAssertTrue(try store.load().pendingCaptureRequests.contains { $0.uid == "delayed" })
        scheduler.stop()
        clock.value = Date(timeIntervalSince1970: 116)
        let restarted = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store, now: { clock.value })
        restarted.start()
        for _ in 0..<8 where driver.captureCallCountByUID["delayed"] == nil { await restarted.tick() }
        XCTAssertEqual(driver.captureCallCountByUID["delayed"], 1)
        restarted.stop()
    }

    func testHungDriverCleanupCannotHoldSchedulerAfterUITimeout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = ControlledAutoReplyDriver(capturesByUID: ["healthy": [["message"]]])
        driver.discoverNeverReturns = true
        driver.cleanupNeverReturns = true
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: AutoReplyStore(rootDirectory: root), uiOperationTimeout: .milliseconds(20))
        scheduler.start()
        let started = Date()
        await scheduler.tick()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.3)
        driver.discoverNeverReturns = false
        driver.discoveries = [.init(uid: "healthy", hasUnreadEvidence: true)]
        scheduler.requestAXRefresh()
        for _ in 0..<20 {
            await scheduler.tick()
            if driver.sendCallCount > 0 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(driver.sendCallCount, 1)
        XCTAssertTrue(scheduler.isRunning)
        scheduler.stop()
    }

    func testSentHandoffSupplementCannotQueueSameAcknowledgmentAgain() throws {
        let uid = "PDD-NAME-handoff"
        let capture = AutoReplyCapture(uid: uid, fullHistory: [],
            batch: .incomingHandoff(key: "same-transfer", cursor: .empty), customerCursor: .empty,
            unexpectedServiceMessageIDs: [])
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: capture, reply: "I can help.", deliveryOutcome: .sent,
            confirmedServiceMessageID: "sent", retries: 0, nextAttemptAt: nil, lastError: nil)
        source.pendingSupplement = capture
        var state = AutoReplyPersistentState.empty
        state.jobs = [source]
        state.nextSequence = 1

        XCTAssertFalse(state.advanceSourceAndPromoteSupplement(at: 0))
        XCTAssertEqual(state.jobs.count, 1)
        XCTAssertNil(state.jobs[0].pendingSupplement)
    }

    func testCoveredSupplementFiltersAcknowledgmentButRetainsNewCustomerMessage() throws {
        let uid = "PDD-NAME-handoff"
        let capture = AutoReplyCapture(uid: uid, fullHistory: [],
            batch: .incomingHandoff(key: "same-transfer", cursor: .empty), customerCursor: .empty,
            unexpectedServiceMessageIDs: [])
        let newCapture = try makeFrozenCapture(uid: uid, ids: ["new-question"], after: .empty)
        let batch = try XCTUnwrap(newCapture.batch)
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: capture, reply: "I can help.", deliveryOutcome: .sent,
            confirmedServiceMessageID: "sent", retries: 0, nextAttemptAt: nil, lastError: nil)
        source.pendingSupplement = AutoReplyCapture(uid: uid, fullHistory: newCapture.fullHistory,
            batch: .init(startCursor: .empty, endCursor: batch.endCursor,
                events: capture.batch!.events + batch.events, targetCustomerJSONL: batch.targetCustomerJSONL),
            customerCursor: batch.endCursor, unexpectedServiceMessageIDs: [])
        var state = AutoReplyPersistentState.empty
        state.jobs = [source]
        state.nextSequence = 1

        XCTAssertTrue(state.advanceSourceAndPromoteSupplement(at: 0))
        XCTAssertEqual(state.jobs[1].capture.batch?.events.map(\.messageID), ["new-question"])
    }

    func testRestartRecoversLatestUnsentOCRLookupFailureWithoutReplayingSentJobs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-ocr"
        let capture = try makeFrozenCapture(uid: uid, ids: ["ocr-provisional-temp"], after: .empty)
        var state = AutoReplyPersistentState.empty
        state.jobs = [AutoReplyJob(id: UUID(), uid: uid, sequence: 104, state: .failed,
            capture: capture, reply: "Please send your times.", deliveryOutcome: .notSent,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "当前列表前两个同昵称会话均不包含目标消息；已丢弃当前批次并继续")]
        state.nextSequence = 104
        state.answeredCursors[uid] = capture.customerCursor
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        try AutoReplyTransactionalStore(rootDirectory: root).archiveTerminal(state.jobs[0])
        let archivedURL = root.appendingPathComponent("archive/records/\(state.jobs[0].id).json")
        let archived = try Data(contentsOf: archivedURL)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)

        XCTAssertFalse(scheduler.isRunning)
        XCTAssertEqual(scheduler.jobs.map(\.state), [.failed, .ready])
        XCTAssertNotEqual(scheduler.jobs[0].id, scheduler.jobs[1].id)
        XCTAssertEqual(scheduler.answeredCursor(uid), .empty)
        XCTAssertEqual(try store.load().jobs[1].reply, "Please send your times.")
        scheduler.start()
        for _ in 0..<10 {
            await scheduler.tick()
            if driver.sendCallCount > 0 { break }
        }
        scheduler.stop()
        XCTAssertEqual(driver.sendCallCount, 1)
        XCTAssertEqual(scheduler.jobs[1].deliveryOutcome, .sent)
        XCTAssertEqual(try Data(contentsOf: archivedURL), archived)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            root.appendingPathComponent("archive/records/\(scheduler.jobs[1].id).json").path))

        state.jobs[0].state = .completed
        state.jobs[0].deliveryOutcome = .sent
        state.answeredCursors[uid] = capture.customerCursor
        try store.save(state)
        let sentScheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        XCTAssertEqual(sentScheduler.jobs[0].state, .completed)
        XCTAssertEqual(sentScheduler.answeredCursor(uid), capture.customerCursor)
    }

    func testGeneratedImageSelectionPersistsAndReachesDeliveryWithStableJobID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try makeDatasetReplyImageFixture(root: root)
        let uid = "PDD-NAME-image"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["card-sample-request"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: FixedImageReplyGenerator(image: image), store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 })
        scheduler.start()
        var persistedID: UUID?
        for _ in 0..<50 {
            await scheduler.tick()
            if let job = try store.load().jobs.first(where: { !$0.outgoingImages.isEmpty }) {
                XCTAssertEqual(job.outgoingImages, [image])
                persistedID = job.id
            }
            if driver.sendCallCount > 0 { break }
            try await Task.sleep(for: .milliseconds(3))
        }
        scheduler.stop()
        XCTAssertEqual(driver.sentOutgoingImages, [[image]])
        XCTAssertEqual(driver.sentImageDeliveryIDs, [try XCTUnwrap(persistedID)])
        XCTAssertEqual(driver.sentTexts, ["Here is the card sample."])
    }
    func testIncomingTransferFailureAcknowledgesOnceAndDoesNotCreateTransferLoop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-incoming"
        let history = [PDDChatMessage(id: "old", sender: .customer, content: "I want to return this item.",
            displayTime: nil, kind: .text, capturedAt: Date())]
        let cursor = try AutoReplyTimeline.make(messages: history).cursor
        let capture = AutoReplyCapture(uid: uid, fullHistory: history,
            batch: .incomingHandoff(key: "boundary", cursor: cursor), customerCursor: cursor,
            unexpectedServiceMessageIDs: [])
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.captureOverridesByUID[uid] = capture
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let store = AutoReplyStore(rootDirectory: root)
        let generator = AlwaysFailingCodexGenerator(error: CodexProcessError.timeout(60))
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 })
        scheduler.start()
        for _ in 0..<50 {
            await scheduler.tick()
            if driver.sendCallCount > 0 { break }
            try await Task.sleep(for: .milliseconds(3))
        }
        XCTAssertEqual(driver.sentTexts, ["I’ve received your conversation and am here to continue helping you."])
        XCTAssertTrue(driver.transferredUIDs.isEmpty)
        XCTAssertTrue(try store.load().transferTasks.isEmpty)
        let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: root, uid: uid)
        XCTAssertTrue(closed.contains(FrozenCustomerBatch.incomingHandoffPrefix + "boundary"))
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        for _ in 0..<10 { await scheduler.tick() }
        XCTAssertEqual(driver.sendCallCount, 1)
        let log = try String(contentsOf: root.appendingPathComponent("logs/automation-steps.jsonl"))
        XCTAssertTrue(log.contains("incoming-handoff-fallback-ready"))
        XCTAssertTrue(log.contains("reply-delivery-confirmed"))
        scheduler.stop()
    }

    func testConfirmed429CreatesCourtesyReplyAndTransferWithoutGenerationRetry() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-codex-429-transfer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-codex-429"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["你好"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let generator = AlwaysFailingCodexGenerator(
            error: AutoReplyCodexGeneratorError.commandFailed(1, "HTTP 429 rate limit")
        )
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3)
        )
        scheduler.start()

        for _ in 0..<60 {
            await scheduler.tick()
            if try store.load().transferTasks.first?.state == .completed { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        let callCount = await generator.calls()
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(driver.sentTexts, ["我为您转接同事继续协助。"])
        XCTAssertEqual(driver.transferredUIDs, [uid])
        XCTAssertEqual(try store.load().transferTasks.first?.state, .completed)
    }

    func testConfirmed404RetriesOneFreshTurnThenCreatesTransfer() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-codex-404-transfer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-codex-404"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["你好"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let generator = AlwaysFailingCodexGenerator(
            error: AutoReplyCodexGeneratorError.commandFailed(1, "HTTP 404 model not found")
        )
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3),
            now: { clock.value }
        )
        scheduler.start()

        for _ in 0..<80 {
            clock.value = clock.value.addingTimeInterval(2)
            await scheduler.tick()
            if try store.load().transferTasks.first?.state == .completed { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        let callCount = await generator.calls()
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(driver.sentTexts.count, 1)
        XCTAssertEqual(driver.transferredUIDs, [uid])
        XCTAssertEqual(try store.load().transferTasks.first?.state, .completed)
    }

    func testLegacyTransferPlaceholderIsNeverExecutedAfterUpgrade() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-legacy-transfer-placeholder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-legacy-transfer"
        let jobID = UUID()
        var state = AutoReplyPersistentState.empty
        let completedJob = AutoReplyJob(
            id: jobID, uid: uid, sequence: 1, state: .completed,
            capture: try makeFrozenCapture(uid: uid, ids: ["old"], after: .empty),
            reply: "旧回复", deliveryOutcome: .sent,
            confirmedServiceMessageID: "service-old", retries: 0,
            nextAttemptAt: nil, lastError: nil
        )
        state.jobs = [completedJob]
        state.transferTasks = [AutoReplyTransferTask(
            id: UUID(), sourceJobID: jobID, uid: uid, revision: completedJob.revision,
            reason: .customerExplicitlyRequestedHuman,
            state: .placeholderPending, createdAt: Date(timeIntervalSince1970: 1)
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: TransferReplyGenerator(), store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertTrue(driver.transferredUIDs.isEmpty)
        XCTAssertEqual(try store.load().transferTasks.first?.state, .placeholderPending)
    }

    func testReplyThenTransferPersistsTransferTaskBeforeTextDeliveryRuns() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-transfer-before-delivery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-transfer-before-delivery"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["我要人工客服"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3)
        )
        scheduler.setDeliveryEnabled(false)
        scheduler.start()

        for _ in 0..<40 {
            await scheduler.tick()
            if scheduler.jobs.contains(where: { $0.state == .ready }) { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        XCTAssertEqual(driver.sendCallCount, 0)
        XCTAssertTrue(scheduler.jobs.contains { $0.state == .ready })
        let state = try store.load()
        XCTAssertEqual(state.transferTasks.count, 1)
        let task = try XCTUnwrap(state.transferTasks.first)
        XCTAssertEqual(task.uid, uid)
        XCTAssertEqual(task.sourceJobID, scheduler.jobs[0].id)
        XCTAssertEqual(task.state, .pending)
    }

    func testReplyThenTransferAttemptsCourtesyTextOnlyOnceWhenSendFailsBeforeInvocation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-transfer-send-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-transfer-send-failure"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["我要人工客服"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        driver.deliveryResults = [.failedBeforeSend("输入框定位失败")]
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3)
        )
        scheduler.start()

        for _ in 0..<40 {
            await scheduler.tick()
            if scheduler.jobs.contains(where: { $0.state == .completed }) { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        XCTAssertEqual(driver.sendCallCount, 1)
        XCTAssertEqual(scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .notSent)
        XCTAssertEqual(try store.load().transferTasks.count, 1)
    }

    func testReplyThenTransferKeepsTransferTaskWhenTextDeliveryIsUncertain() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-transfer-uncertain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-transfer-uncertain"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["我要人工客服"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        driver.deliveryResults = [.uncertain("气泡核对失败")]
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3)
        )
        scheduler.start()

        for _ in 0..<40 {
            await scheduler.tick()
            if scheduler.jobs.contains(where: { $0.state == .completed }) { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        XCTAssertEqual(driver.sendCallCount, 1)
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .uncertain)
        XCTAssertEqual(try store.load().transferTasks.count, 1)
    }

    func testReplyThenTransferSendsTextThenExecutesTransferOnce() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-transfer-placeholder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-transfer"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["我要人工客服"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3)
        )
        scheduler.start()

        for _ in 0..<40 {
            await scheduler.tick()
            if scheduler.jobs.contains(where: { $0.state == .completed }) { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
        for _ in 0..<6 where driver.transferredUIDs.isEmpty { await scheduler.tick() }

        XCTAssertEqual(driver.sentTexts, ["好的，我帮您转人工处理～"])
        XCTAssertEqual(driver.transferredUIDs, [uid])
        XCTAssertTrue(scheduler.jobs.allSatisfy { $0.state == .completed })
        let stateURL = root.appendingPathComponent("state.json")
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any]
        )
        let tasks = try XCTUnwrap(object["transferTasks"] as? [[String: Any]])
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks[0]["uid"] as? String, uid)
        XCTAssertEqual(tasks[0]["reason"] as? String, "customer_explicitly_requested_human")
        XCTAssertEqual(tasks[0]["state"] as? String, "completed")
        XCTAssertNotNil(tasks[0]["sourceJobID"] as? String)
    }

    func testProvenPrecommitTransferFailureRetriesAfterCooldownWhileOtherCustomerCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let driver = ControlledAutoReplyDriver(capturesByUID: ["PDD-transfer": [["我要人工客服"]], "PDD-other": [["你好"]]])
        driver.discoveries = [.init(uid: "PDD-transfer", hasUnreadEvidence: true), .init(uid: "PDD-other", hasUnreadEvidence: true)]
        driver.transferPrecommitFailures = 1
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: TransferAwareReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 2, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        scheduler.start(); defer { scheduler.stop() }
        for _ in 0..<100 {
            await scheduler.tick()
            if try store.load().transferTasks.first?.nextAttemptAt != nil,
               driver.sentTexts.contains("回复:你好") { break }
            try await Task.sleep(nanoseconds: 3_000_000)
        }
        let pending = try XCTUnwrap(store.load().transferTasks.first)
        XCTAssertEqual(pending.state, .pending)
        XCTAssertEqual(pending.nextAttemptAt, clock.value.addingTimeInterval(15))
        XCTAssertEqual(driver.transferredUIDs, ["PDD-transfer"])
        XCTAssertTrue(driver.sentTexts.contains("回复:你好"))
        for _ in 0..<5 { await scheduler.tick() }
        XCTAssertEqual(driver.transferredUIDs.count, 1)
        clock.value = clock.value.addingTimeInterval(16)
        for _ in 0..<20 {
            await scheduler.tick()
            if try store.load().transferTasks.first?.state == .completed { break }
        }
        XCTAssertEqual(try store.load().transferTasks.first?.state, .completed)
        XCTAssertEqual(driver.transferredUIDs, ["PDD-transfer", "PDD-transfer"])
    }

    func testReplyThenTransferBoundsProvenPrecommitRetries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let uid = "PDD-NAME-transfer-retry-limit"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["我要人工客服"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        driver.transferPrecommitFailures = 10
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        scheduler.start()
        defer { scheduler.stop() }

        for attempt in 1...3 {
            for _ in 0..<80 {
                await scheduler.tick()
                if driver.transferredUIDs.count == attempt { break }
                try await Task.sleep(for: .milliseconds(3))
            }
            XCTAssertEqual(driver.transferredUIDs.count, attempt)
            clock.value = clock.value.addingTimeInterval(15)
        }
        for _ in 0..<20 { await scheduler.tick() }

        XCTAssertEqual(driver.transferredUIDs, [uid, uid, uid])
        XCTAssertEqual(driver.sendCallCount, 1)
        XCTAssertEqual(try store.load().transferTasks.first?.state, .failed)
    }

    func testReplyThenTransferResumesReadOnlyVerificationAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let uid = "PDD-NAME-transfer-verification"
        let target = "middlePanel_list_1795937090550"
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [[target]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        driver.deliveryResults = [.uncertain("reply verification still pending")]
        let submission = PDDReplyThenTransferAttempt(recipient: "客服乙", recipientIndex: 1,
            priorNotices: [:], submittedAt: clock.value, reasonText: "require support")
        driver.replyThenTransferSubmission = submission
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        scheduler.start()
        for _ in 0..<80 {
            await scheduler.tick()
            if try store.load().transferTasks.first?.submission != nil { break }
            try await Task.sleep(for: .milliseconds(3))
        }
        let pending = try XCTUnwrap(store.load().transferTasks.first)
        XCTAssertEqual(driver.replyThenTransferReasons, [.customerExplicitlyRequestedHuman])
        XCTAssertEqual(pending.reason, .customerExplicitlyRequestedHuman)
        XCTAssertEqual(pending.submission, submission)
        XCTAssertEqual(pending.nextAttemptAt, clock.value.addingTimeInterval(2))
        XCTAssertEqual(driver.transferredUIDs, [uid])
        XCTAssertEqual(driver.sendCallCount, 1)
        scheduler.stop()

        let restoredDriver = ControlledAutoReplyDriver(capturesByUID: [:])
        restoredDriver.replyThenVerificationResults = [.ambiguous("no notice yet"), .confirmed(agentLabel: "客服乙")]
        let restored = try AutoReplyScheduler(driver: restoredDriver, generator: TransferReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 1, availableMemoryBytes: { 64 << 30 }, now: { clock.value })
        restored.start()
        defer { restored.stop() }
        for _ in 0..<5 { await restored.tick() }
        XCTAssertTrue(restoredDriver.recheckedTransferTargets.isEmpty)
        clock.value = clock.value.addingTimeInterval(2)
        for _ in 0..<20 {
            await restored.tick()
            if !restoredDriver.recheckedTransferTargets.isEmpty { break }
        }
        XCTAssertEqual(try store.load().transferTasks.first?.nextAttemptAt, submission.submittedAt.addingTimeInterval(5))
        clock.value = submission.submittedAt.addingTimeInterval(5)
        for _ in 0..<20 {
            await restored.tick()
            if try store.load().transferTasks.first?.state == .completed { break }
        }
        XCTAssertEqual(try store.load().transferTasks.first?.state, .completed)
        XCTAssertEqual(restoredDriver.recheckedTransferTargets, [Set([target]), Set([target])])
        XCTAssertTrue(restoredDriver.transferredUIDs.isEmpty)
        XCTAssertEqual(restoredDriver.sendCallCount, 0)
    }

    func testFailedTransferIsIsolatedAndDoesNotStopOtherCustomers() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-transfer-isolated-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let transferUID = "PDD-NAME-transfer-fails"
        let otherUID = "PDD-NAME-other"
        let driver = ControlledAutoReplyDriver(capturesByUID: [
            transferUID: [["我要人工客服"]], otherUID: [["你好"]]
        ])
        driver.discoveries = [
            .init(uid: transferUID, hasUnreadEvidence: true),
            .init(uid: otherUID, hasUnreadEvidence: true)
        ]
        driver.transferResults = [.failed("没有可用客服")]
        let store = AutoReplyStore(rootDirectory: root)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: TransferAwareReplyGenerator(), store: store,
            configuredMaximumConcurrentGenerations: 2,
            availableMemoryBytes: { 64 << 30 }, uiOperationTimeout: .seconds(3)
        )
        scheduler.start()

        for _ in 0..<80 {
            await scheduler.tick()
            let state = try store.load()
            if state.transferTasks.first?.state == .failed,
               scheduler.jobs.filter({ $0.state == .completed }).count == 2 { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        let state = try store.load()
        XCTAssertEqual(state.transferTasks.first?.state, .failed)
        XCTAssertEqual(driver.transferredUIDs, [transferUID])
        XCTAssertTrue(scheduler.isRunning)
        XCTAssertEqual(Set(driver.sentTexts), ["好的，我帮您转人工处理～", "回复:你好"])
    }

    func testReplyNeverCreatesTransferPlaceholder() async throws {
        let uid = "PDD-NAME-reply-only"
        let fixture = try SchedulerFixture(capturesByUID: [uid: [["退款多久到账"]]])
        fixture.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]

        await fixture.runUntilCompletedJobs(1)

        XCTAssertEqual(fixture.driver.sentTexts, ["回复:退款多久到账"])
        let state = try AutoReplyStore(rootDirectory: fixture.root).load()
        XCTAssertTrue(state.transferTasks.isEmpty)
    }

    func testReadyReplyRunsBeforePendingSupplementCapture() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-ready-before-supplement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let supplementUID = "PDD-supplement"
        var source = AutoReplyJob(
            id: UUID(), uid: supplementUID, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: supplementUID, ids: ["A"], after: .empty),
            reply: "回复:A", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil,
            supplementCapturePending: true
        )
        source.supplementCapturePending = true
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [.init(
            uid: supplementUID, kind: .supplement,
            baseCursor: source.capture.customerCursor, sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [supplementUID: [["C"]]])
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertEqual(driver.sentTexts, ["回复:A"])
        XCTAssertEqual(driver.captureCallCount, 0)
    }

    func testDeliveryUsesSenderValidationWithoutSchedulerPreflight() async throws {
        let uid = "PDD-ready"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]

        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.driver.preflightCallCount, 0)
        XCTAssertEqual(f.driver.sendCallCount, 1)
    }

    func testPersistentUnreadRedDotCanCreateFreshAttemptAfterTwoCaptureFailures() async throws {
        let uid = "PDD-reappearing"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]], now: { clock.value })
        f.driver.captureErrorsByUID[uid] = CocoaError(.fileReadUnknown)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(3)
        XCTAssertEqual(f.driver.captureCallCountByUID[uid], 2)

        clock.value = Date(timeIntervalSince1970: 116)
        f.driver.captureErrorsByUID[uid] = nil
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()
        await f.runTicks(4)

        XCTAssertEqual(f.driver.captureCallCountByUID[uid], 3)
        XCTAssertTrue(f.scheduler.jobs.contains { $0.uid == uid })
    }

    func testSupplementRetryDoesNotAttemptImageCaptureTwice() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-image-attempt-once-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-image"
        let source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .queued,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil,
            supplementCapturePending: true
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [.init(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor,
            sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["B"]]])
        driver.captureErrorsByUID[uid] = CocoaError(.fileReadUnknown)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()
        driver.captureErrorsByUID[uid] = nil
        for _ in 0..<5 where driver.captureIncludeImages.count < 2 { await scheduler.tick() }

        XCTAssertEqual(driver.captureIncludeImages, [true, false])
        XCTAssertTrue(try store.load().jobs[0].imageCaptureAttempted)
    }

    func testHistoricalPendingVideoCannotBlockPreparedCurrentVideoGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let old = try makeVideoCapture(uid: uid, messageID: "old-video")
        let history = old.fullHistory + [PDDChatMessage(id: "new-video", sender: .customer,
            content: "[视频]", displayTime: nil, kind: .video, capturedAt: Date(timeIntervalSince1970: 3))]
        let timeline = try AutoReplyTimeline.make(messages: history)
        let attachment = videoAttachment(messageID: "new-video")
        let capture = AutoReplyCapture(uid: uid, fullHistory: history,
            batch: try timeline.freeze(after: old.customerCursor), customerCursor: timeline.cursor,
            unexpectedServiceMessageIDs: [], videoAttachments: [attachment])
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [.init(id: UUID(), uid: uid, sequence: 1, state: .queued, capture: capture,
            reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0,
            nextAttemptAt: nil, lastError: nil, videoAttachments: [attachment])]
        state.pendingVideoBatches = [.init(uid: uid, capture: old, expectedMessageIDs: ["old-video"])]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let generator = ControlledReplyGenerator(delayNanoseconds: 1_000_000_000)
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }
        await scheduler.tick()
        for _ in 0..<100 where generator.targetIDs.isEmpty { await Task.yield() }
        XCTAssertEqual(scheduler.jobs.first?.state, .generating)
        XCTAssertEqual(generator.targetIDs, [["new-video"]])
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.count, 1)
    }

    func testCurrentUnpreparedVideoWaitsWhileAnotherCustomerGenerates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try makeVideoCapture(uid: "PDD-one", messageID: "video-1")
        let text = try makeFrozenCapture(uid: "PDD-two", ids: ["text-2"], after: .empty)
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.jobs = [video, text].enumerated().map { index, capture in
            AutoReplyJob(id: UUID(), uid: capture.uid, sequence: index + 1, state: .queued,
                         capture: capture, reply: nil, deliveryOutcome: nil,
                         confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        }
        state.pendingVideoBatches = [.init(uid: video.uid, capture: video, expectedMessageIDs: ["video-1"])]
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let generator = ControlledReplyGenerator(delayNanoseconds: 1_000_000_000)
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }
        await scheduler.tick()
        for _ in 0..<100 where generator.targetIDs.isEmpty { await Task.yield() }
        XCTAssertEqual(scheduler.jobs.first?.state, .queued)
        XCTAssertEqual(generator.targetIDs, [["text-2"]])
    }

    func testOneVideoCompletionResolvesEveryPendingCaptureAndKeepsLaterText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try makeVideoCapture(uid: "PDD-one", messageID: "video-1")
        let history = video.fullHistory + [PDDChatMessage(id: "later-text", sender: .customer,
            content: "check this", displayTime: nil, kind: .text, capturedAt: Date(timeIntervalSince1970: 3))]
        let timeline = try AutoReplyTimeline.make(messages: history)
        let latest = AutoReplyCapture(uid: video.uid, fullHistory: history,
            batch: try timeline.freeze(after: .empty), customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [])
        var state = AutoReplyPersistentState.empty
        state.pendingVideoBatches = [video, latest].map {
            .init(uid: video.uid, capture: $0, expectedMessageIDs: ["video-1"])
        }
        let store = AutoReplyStore(rootDirectory: root); try store.save(state)
        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        await scheduler.receiveVideoTransferEvent(.init(uid: video.uid, messageID: "video-1",
            phase: .readyForGeneration, attachment: videoAttachment(messageID: "video-1"), diagnostic: "prepared_frames=8"))
        XCTAssertTrue(scheduler.pendingVideoBatchesSnapshot.isEmpty)
        XCTAssertEqual(scheduler.jobs.count, 1)
        XCTAssertEqual(scheduler.jobs.first?.capture.batch?.events.map(\.messageID), ["video-1", "later-text"])
        XCTAssertEqual(scheduler.jobs.first?.videoAttachments.map(\.messageID), ["video-1"])
        let log = try String(contentsOf: root.appendingPathComponent("logs/automation-steps.jsonl"))
        XCTAssertTrue(log.contains("prepared_frames=8"))
    }

    func testVerifiedVideoAndLaterTextCombineBeforeNextHostedGenerationAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try preparedVideoFollowupState(root: root)
        let video = state.jobs[1]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ActiveDeliveryOrderingGenerator()
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        scheduler.start()
        await scheduler.tick()
        scheduler.stop()

        let saved = try store.load()
        XCTAssertEqual(saved.jobs.count, 2)
        XCTAssertEqual(saved.jobs[0].reply, "first video reply")
        XCTAssertEqual(saved.jobs[0].deliveryOutcome, .sent)
        XCTAssertEqual(saved.jobs[1].id, video.id)
        XCTAssertEqual(saved.jobs[1].capture.batch?.events.map(\.messageID), ["video-4", "text-5"])
        XCTAssertEqual(saved.jobs[1].videoAttachments, video.capture.videoAttachments)
        XCTAssertTrue(saved.pendingCaptureRequests.isEmpty)
        XCTAssertTrue(driver.mediaCaptureIDs.isEmpty, "Already prepared video must be reused")
        XCTAssertTrue(generator.captures.isEmpty, "Persist consolidated targets before dispatch")

        let restartedGenerator = ActiveDeliveryOrderingGenerator()
        let restarted = try AutoReplyScheduler(driver: driver, generator: restartedGenerator, store: store)
        restarted.start(); defer { restarted.stop() }
        for _ in 0..<40 {
            await restarted.tick()
            if restarted.jobs.allSatisfy({ $0.state == .completed }) { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(restartedGenerator.captures.map { $0.batch?.events.map(\.messageID) }, [["video-4", "text-5"]])
        XCTAssertEqual(driver.sentTexts, ["reply:text-5,video-4"])
        XCTAssertEqual(restarted.jobs.count, 2)
        XCTAssertEqual(restarted.jobs[1].deliveryOutcome, .sent)
    }

    func testPreparedVideoFollowupPreservesAlreadyFrozenRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try preparedVideoFollowupState(root: root)
        let video = state.jobs[1]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: root)
        let frozen = try PinduoduoV2RequestBuilder(rootDirectory: root, now: { Date(timeIntervalSince1970: 10) })
            .freeze(localJobID: video.id, capture: video.capture)
        try outbox.save(frozen)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ActiveDeliveryOrderingGenerator()
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        scheduler.start(); defer { scheduler.stop() }

        for _ in 0..<40 {
            await scheduler.tick()
            if driver.sendCallCount == 2 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(generator.captures.map { $0.batch?.events.map(\.messageID) }, [["video-4"], ["text-5"]])
        XCTAssertEqual(try outbox.load(video.id), frozen)
        XCTAssertEqual(scheduler.jobs.first(where: { $0.id == video.id })?.capture.batch, video.capture.batch)
    }

    func testPreparedVideoFollowupKeepsEarlierDraftAndOtherCustomerMoving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = try preparedVideoFollowupState(root: root, priorDelivered: false)
        let other = try makeFrozenCapture(uid: "GZC-000002", ids: ["other-question"], after: .empty)
        state.jobs.append(.init(id: UUID(), uid: other.uid, sequence: 5, state: .queued, capture: other,
            reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil))
        state.nextSequence = 5
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ActiveDeliveryOrderingGenerator()
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 2, availableMemoryBytes: { 64 << 30 })
        scheduler.start(); defer { scheduler.stop() }

        await scheduler.tick()
        for _ in 0..<50 where generator.captures.isEmpty { await Task.yield() }
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["other-question"])
        for _ in 0..<40 {
            await scheduler.tick()
            if driver.sendCallCount == 3 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(scheduler.jobs.count, 3)
        XCTAssertEqual(generator.captures.map { $0.batch?.events.map(\.messageID) }, [["other-question"], ["video-4", "text-5"]])
        XCTAssertTrue(driver.mediaCaptureIDs.isEmpty)
        let sourceReply = try XCTUnwrap(driver.sentTexts.firstIndex(of: "first video reply"))
        let combinedReply = try XCTUnwrap(driver.sentTexts.firstIndex(of: "reply:text-5,video-4"))
        XCTAssertLessThan(sourceReply, combinedReply)
    }

    private func preparedVideoFollowupState(root: URL, priorDelivered: Bool = true) throws -> AutoReplyPersistentState {
        let uid = "GZC-000001"
        let messages = [
            PDDChatMessage(id: "video-3", sender: .customer, content: "[视频]", displayTime: nil, kind: .video, capturedAt: Date(timeIntervalSince1970: 1)),
            PDDChatMessage(id: "video-4", sender: .customer, content: "[视频]", displayTime: nil, kind: .video, capturedAt: Date(timeIntervalSince1970: 2)),
            PDDChatMessage(id: "text-5", sender: .customer, content: "check", displayTime: nil, kind: .text, capturedAt: Date(timeIntervalSince1970: 3))
        ]
        func capture(through count: Int, after start: Int, prepared: [AutoReplyVideoAttachment] = []) throws -> AutoReplyCapture {
            let history = Array(messages.prefix(count))
            let timeline = try AutoReplyTimeline.make(messages: history)
            let cursor = try XCTUnwrap(timeline.prefixCursor(at: start))
            return .init(uid: uid, fullHistory: history, batch: try timeline.freeze(after: cursor),
                customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [], videoAttachments: prepared)
        }
        let first = try capture(through: 1, after: 0, prepared: [videoAttachment(messageID: "video-3")])
        let next = try capture(through: 2, after: 1, prepared: [videoAttachment(messageID: "video-4")])
        let staged = try capture(through: 3, after: 1)
        var source = AutoReplyJob(id: UUID(), uid: uid, sequence: 3, state: priorDelivered ? .completed : .ready,
            capture: first, reply: "first video reply", deliveryOutcome: priorDelivered ? .sent : nil,
            confirmedServiceMessageID: priorDelivered ? "service-3" : nil, retries: 0, nextAttemptAt: nil, lastError: nil)
        source.sendWasInvoked = priorDelivered
        source.supplementCapturePending = true
        let video = AutoReplyJob(id: UUID(), uid: uid, sequence: 4, state: .queued,
            capture: next, reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil, videoAttachments: next.videoAttachments)
        var request = AutoReplyCaptureRequest(uid: uid, kind: .supplement,
            baseCursor: first.customerCursor, sourceJobID: source.id)
        request.stagedCapture = staged
        request.stagedCaptureAt = Date(timeIntervalSince1970: 10)
        request.remainingMediaMessageIDs = ["video-4"]
        request.replyTargetsVerified = true
        var state = AutoReplyPersistentState.empty
        state.jobs = [source, video]
        state.nextSequence = 4
        if priorDelivered { state.answeredCursors[uid] = first.customerCursor }
        state.pendingCaptureRequests = [request]
        let receipts = CustomerMessageReceipts(root: root)
        try receipts.capture(first)
        if priorDelivered { try receipts.replied(first) }
        try receipts.capture(staged)
        return state
    }

    func testCompletedVideoQueuesBehindExistingJobForSameUID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-video-head-of-line-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let existing = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .queued,
            capture: try makeFrozenCapture(uid: uid, ids: ["text-1"], after: .empty),
            reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        let videoCapture = try makeVideoCapture(uid: uid, messageID: "video-1")
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [existing]
        state.pendingVideoBatches = [PDDPendingVideoBatch(
            uid: uid, capture: videoCapture, expectedMessageIDs: ["video-1"]
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let generator = ControlledReplyGenerator(delayNanoseconds: 1_000_000_000)
        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: generator, store: store,
            configuredMaximumConcurrentGenerations: 4,
            availableMemoryBytes: { 64 << 30 }
        )
        scheduler.start()

        await scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "video-1", phase: .readyForGeneration,
            attachment: videoAttachment(messageID: "video-1")
        ))
        await scheduler.tick()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(generator.targetIDs, [["text-1"]])
        XCTAssertEqual(scheduler.jobs[1].state, .queued)
    }

    func testPendingVideoEvidenceDoesNotBlockNewMessageCaptureForSameUID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-video-does-not-block-capture-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let videoCapture = try makeVideoCapture(uid: uid, messageID: "video-1")
        var state = AutoReplyPersistentState.empty
        state.answeredCursors[uid] = videoCapture.customerCursor
        state.pendingVideoBatches = [PDDPendingVideoBatch(
            uid: uid, capture: videoCapture, expectedMessageIDs: ["video-1"]
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["text-2"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()
        await scheduler.tick()

        XCTAssertEqual(driver.captureCallCountByUID[uid], 1)
        XCTAssertEqual(scheduler.jobs.count, 1)
        XCTAssertEqual(scheduler.jobs.first?.capture.batch?.events.map(\.messageID), ["text-2"])
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.count, 1)
    }

    func testOrdinaryCaptureJoinsNewTextWithoutDuplicatingPendingVideoMessage() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-pending-video-message-dedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let videoCapture = try makeVideoCapture(uid: uid, messageID: "video-1")
        var state = AutoReplyPersistentState.empty
        state.answeredCursors[uid] = videoCapture.customerCursor
        state.pendingVideoBatches = [PDDPendingVideoBatch(
            uid: uid, capture: videoCapture, expectedMessageIDs: ["video-1"]
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["video-1", "text-2"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()
        await scheduler.tick()

        XCTAssertTrue(scheduler.jobs.isEmpty)
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.first?.capture.batch?.events.map(\.messageID), ["video-1", "text-2"])
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.count, 1)
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.first?.expectedMessageIDs, ["video-1"])
    }

    func testCompletedJobPreventsStalePendingVideoBatchFromBeingPromotedAgain() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-stale-pending-video-dedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let messageID = "video-1"
        let capture = try makeVideoCapture(uid: uid, messageID: messageID)
        let completed = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: capture, reply: "done", deliveryOutcome: .sent,
            confirmedServiceMessageID: "service-1", retries: 0,
            nextAttemptAt: nil, lastError: nil
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [completed]
        state.pendingVideoBatches = [PDDPendingVideoBatch(
            uid: uid, capture: capture, expectedMessageIDs: [messageID]
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        await scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: messageID, phase: .readyForGeneration,
            attachment: videoAttachment(messageID: messageID)
        ))

        XCTAssertEqual(scheduler.jobs.count, 1)
        XCTAssertTrue(scheduler.pendingVideoBatchesSnapshot.isEmpty)
    }

    func testSupplementVideoWaitsForPreparedEvidenceBeforeEnteringQueue() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-video-supplement-evidence-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let messageID = "video-1"
        var pendingVideo = try makeVideoCapture(uid: uid, messageID: messageID)
        pendingVideo.pendingVideoMessageIDs = [messageID]
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: try makeFrozenCapture(uid: uid, ids: ["text-1"], after: .empty),
            reply: "first", deliveryOutcome: .sent, confirmedServiceMessageID: "service-1",
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        source.pendingSupplement = pendingVideo
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]

        XCTAssertTrue(state.advanceSourceAndPromoteSupplement(at: 0))
        XCTAssertEqual(state.jobs.count, 1, "视频证据未完成前不得创建 queued 任务")
        XCTAssertEqual(state.pendingVideoBatches.map(\.expectedMessageIDs), [[messageID]])

        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        await scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: messageID, phase: .readyForGeneration,
            attachment: videoAttachment(messageID: messageID)
        ))

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(scheduler.jobs[1].state, .queued)
        XCTAssertEqual(scheduler.jobs[1].videoAttachments.map(\.messageID), [messageID])
        XCTAssertTrue(scheduler.jobs[1].capture.pendingVideoMessageIDs.isEmpty)
    }

    func testPreparedVideoEventArrivingBeforeSupplementPromotionIsNotLost() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-video-supplement-ready-first-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let messageID = "video-1"
        var pendingVideo = try makeVideoCapture(uid: uid, messageID: messageID)
        pendingVideo.pendingVideoMessageIDs = [messageID]
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["text-1"], after: .empty),
            reply: "first", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        source.pendingSupplement = pendingVideo
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )

        await scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: messageID, phase: .readyForGeneration,
            attachment: videoAttachment(messageID: messageID)
        ))
        scheduler.start()
        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.count, 1, "上一条发送完成时仍不能创建空视频任务")
        XCTAssertEqual(try store.load().pendingVideoBatches.count, 1)

        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(scheduler.jobs[1].videoAttachments.map(\.messageID), [messageID])
        XCTAssertTrue(try store.load().deferredVideoTransferEvents.isEmpty)
    }

    func testMatchingVideoMarkerSupplementDoesNotCreateThirdJob() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-video-hash-dedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-one"
        let hash = String(repeating: "a", count: 64)
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["text-1"], after: .empty),
            reply: "first", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        source.pendingSupplement = try makeVideoCapture(
            uid: uid, messageID: "video:\(hash)"
        )
        let analysisCapture = try makeVideoCapture(
            uid: uid, messageID: "video-analysis:\(hash)"
        )
        let analysis = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 2, state: .ready,
            capture: analysisCapture, reply: "analysis", deliveryOutcome: nil,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: nil,
            videoAttachments: [videoAttachment(messageID: "video-analysis:\(hash)", sha256: hash)]
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.jobs = [source, analysis]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(scheduler.jobs[0].state, .completed)
        XCTAssertNil(scheduler.jobs[0].pendingSupplement)
        XCTAssertEqual(driver.sentTexts, ["first"])
    }

    func testVideoCompletionArrivingBeforePendingBatchIsRetainedAndPromoted() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1"]

        await f.scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "video-1", phase: .readyForGeneration,
            attachment: videoAttachment(messageID: "video-1")
        ))
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)

        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(f.scheduler.jobs.first?.videoAttachments.map(\.messageID), ["video-1"])
        let saved = try AutoReplyStore(rootDirectory: f.root).load()
        XCTAssertTrue(saved.pendingVideoBatches.isEmpty)
        XCTAssertTrue(saved.deferredVideoTransferEvents.isEmpty)
    }

    func testVideoRecoveryWithoutMatchingVideoRetriesOnceThenStopsBlockingDiscovery() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1"], ["video-1"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)
        XCTAssertEqual(try AutoReplyStore(rootDirectory: f.root).load().pendingVideoBatches.count, 1)

        f.driver.pendingVideoMessageIDsByUID[uid] = []
        f.scheduler.requestVideoRecovery(uid: uid, messageID: "video-1")
        await f.runTicks(1)

        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        let state = try AutoReplyStore(rootDirectory: f.root).load()
        XCTAssertEqual(state.pendingVideoBatches.count, 1)
        XCTAssertTrue(state.pendingCaptureRequests.contains {
            $0.kind == .videoRecovery && $0.videoMessageID == "video-1"
                && $0.tailAttempt == 1
        })

        await f.runTicks(1)
        let recovered = try AutoReplyStore(rootDirectory: f.root).load()
        XCTAssertFalse(recovered.pendingCaptureRequests.contains {
            $0.kind == .videoRecovery && $0.videoMessageID == "video-1"
        })
        XCTAssertTrue(recovered.pendingVideoBatches.isEmpty)
        XCTAssertEqual(recovered.jobs.count, 1)

        let discoveryCount = f.driver.discoverCallCount
        f.scheduler.requestAXRefresh()
        await f.runTicks(4)
        XCTAssertGreaterThan(f.driver.discoverCallCount, discoveryCount)
    }

    func testVideoRecoveryCaptureTargetsOnlyRequestedVideoMessage() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1", "video-2"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1", "video-2"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)

        f.scheduler.requestVideoRecovery(uid: uid, messageID: "video-2")
        await f.runTicks(1)

        XCTAssertEqual(f.driver.videoRecoveryTargets, ["video-2"])
    }

    func testTextAndVideoCaptureWaitsForEvidenceBeforeCreatingCodexJob() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["text-1", "video-1"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]

        await f.runTicks(2)

        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        XCTAssertEqual(try AutoReplyStore(rootDirectory: f.root).load().pendingVideoBatches.count, 1)

        await f.scheduler.receiveVideoTransferEvent(.init(
            uid: uid,
            messageID: "video-1",
            phase: .readyForGeneration,
            attachment: videoAttachment(messageID: "video-1")
        ))

        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(f.scheduler.jobs.first?.videoAttachments.map(\.messageID), ["video-1"])
    }

    func testTwoVideosPromoteOnceInOriginalOrderAndIgnoreDuplicateCompletion() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1", "video-2"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1", "video-2"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)

        await f.scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "video-2", phase: .readyForGeneration,
            attachment: videoAttachment(messageID: "video-2")
        ))
        XCTAssertTrue(f.scheduler.jobs.isEmpty)

        let first = PDDVideoTransferEvent(
            uid: uid, messageID: "video-1", phase: .readyForGeneration,
            attachment: videoAttachment(messageID: "video-1")
        )
        await f.scheduler.receiveVideoTransferEvent(first)
        await f.scheduler.receiveVideoTransferEvent(first)

        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(
            f.scheduler.jobs.first?.videoAttachments.map(\.messageID),
            ["video-1", "video-2"]
        )
    }

    func testContentDuplicateVideoCompletesPendingBatchWithoutCreatingReplyJob() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-duplicate"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-duplicate"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)

        await f.scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "video-duplicate", phase: .duplicate
        ))

        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        let state = try AutoReplyStore(rootDirectory: f.root).load()
        XCTAssertTrue(state.pendingVideoBatches.isEmpty)
        XCTAssertEqual(state.answeredCursors[uid]?.count, 1)
    }

    func testContentDuplicateVideoDoesNotSuppressNewTextInSameBatch() async throws {
        let uid = "PDD-one"
        let f = try SchedulerFixture(capturesByUID: [uid: [["text-1", "video-duplicate"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-duplicate"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)

        await f.scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "video-duplicate", phase: .duplicate
        ))

        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(f.scheduler.jobs[0].capture.batch?.events.map(\.messageID), ["text-1"])
        XCTAssertTrue(f.scheduler.jobs[0].videoAttachments.isEmpty)
    }

    func testVideoFallbackAdvisoryKeepsBatchPendingUntilTerminalFailure() async throws {
        let uid = "PDD-video-fallback"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)
        let event = PDDVideoTransferEvent(
            uid: uid, messageID: "video-1", phase: .fallbackRequired,
            diagnostic: "视频已收到，您希望我重点帮您查看哪个问题？也可以描述一下具体表现。"
        )

        await f.scheduler.receiveVideoTransferEvent(event)
        await f.scheduler.receiveVideoTransferEvent(event)

        XCTAssertEqual(f.scheduler.pendingVideoBatchesSnapshot.count, 1)
        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        XCTAssertNil(try CustomerMessageReceipts(root: f.root).receipts(uid: uid)["video-1"]?.replySentAt)

        await f.scheduler.receiveVideoTransferEvent(.init(uid: uid, messageID: "video-1", phase: .failed))

        XCTAssertTrue(f.scheduler.pendingVideoBatchesSnapshot.isEmpty)
        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(f.scheduler.jobs[0].state, .ready)
        let reply = try XCTUnwrap(f.scheduler.jobs[0].reply)
        XCTAssertTrue(CustomerFacingFallback.productProblemQuestions.contains(reply))
    }

    func testLaterRecoveredVideoResolvesOriginalPendingBatchExactlyOnce() async throws {
        let uid = "PDD-video-recovered"
        let f = try SchedulerFixture(capturesByUID: [uid: [["video-1"]]])
        f.driver.pendingVideoMessageIDsByUID[uid] = ["video-1"]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(2)
        await f.scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "video-1", phase: .fallbackRequired
        ))
        let recovered = PDDVideoTransferEvent(
            uid: uid, messageID: "video-1", phase: .readyForGeneration,
            attachment: videoAttachment(messageID: "video-1"), recovered: true
        )

        await f.scheduler.receiveVideoTransferEvent(recovered)
        await f.scheduler.receiveVideoTransferEvent(recovered)

        XCTAssertEqual(f.scheduler.jobs.count, 1)
        XCTAssertEqual(f.scheduler.jobs[0].state, .queued)
        XCTAssertEqual(f.scheduler.jobs[0].videoAttachments.map(\.messageID), ["video-1"])
    }

    func testRecoveredResentVideoWithSameBytesGetsOwnJobButRepeatedEventDoesNot() async throws {
        let uid = "PDD-video-occurrences"
        let fixture = try SchedulerFixture(capturesByUID: [:])
        let morning = videoAttachment(messageID: "morning", sha256: "identical-content")
        let afternoon = videoAttachment(messageID: "afternoon", sha256: "identical-content")
        for attachment in [morning, afternoon, afternoon] {
            await fixture.scheduler.receiveVideoTransferEvent(.init(uid: uid,
                messageID: attachment.messageID, phase: .readyForGeneration,
                attachment: attachment, recovered: true))
        }
        XCTAssertEqual(fixture.scheduler.jobs.count, 2)
        XCTAssertEqual(fixture.scheduler.jobs.flatMap { $0.videoAttachments.map(\.messageID) }, ["morning", "afternoon"])
        XCTAssertEqual(fixture.scheduler.jobs.map { $0.capture.batch?.events.first?.messageID },
            ["video-analysis:morning", "video-analysis:afternoon"])
    }

    func testExhaustedGenerationFailureParksOnlyThatRevisionWithoutSilencingOtherUID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-generation-failure-continuity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = ControlledAutoReplyDriver(capturesByUID: [
            "GZC-000001": [["A"]],
            "GZC-000002": [["B"]]
        ])
        driver.discoveries = [
            .init(uid: "GZC-000001", hasUnreadEvidence: true),
            .init(uid: "GZC-000002", hasUnreadEvidence: true)
        ]
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: SelectivelyFailingReplyGenerator(failingUID: "GZC-000001"),
            store: AutoReplyStore(rootDirectory: root),
            configuredMaximumConcurrentGenerations: 2,
            availableMemoryBytes: { 64 << 30 },
            now: { clock.value }
        )
        scheduler.start()

        for _ in 0..<180 {
            await scheduler.tick()
            clock.value = clock.value.addingTimeInterval(61)
            if scheduler.jobs.contains(where: { $0.uid == "GZC-000001" && $0.state == .quarantined }),
               scheduler.jobs.contains(where: { $0.uid == "GZC-000002" && $0.state == .completed }) {
                break
            }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        XCTAssertEqual(scheduler.answeredCursor("GZC-000001").count, 0)
        XCTAssertEqual(scheduler.answeredCursor("GZC-000002").count, 1)
        XCTAssertEqual(driver.sentTexts, ["回复:B"])
    }

    func testDiscoveryErrorPublishesHealthWarningButKeepsRunningAndLaterRecovers() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [:], now: { clock.value })
        f.driver.discoverError = FixtureSchedulerError.discovery

        await f.scheduler.tick()

        XCTAssertTrue(f.scheduler.isRunning)
        XCTAssertTrue(f.scheduler.lastRuntimeIssue?.contains("fixture discovery failed") == true)
        XCTAssertNotNil(f.scheduler.latestResourceSnapshot)

        f.driver.discoverError = nil
        clock.value = Date(timeIntervalSince1970: 102)
        await f.scheduler.tick()

        XCTAssertTrue(f.scheduler.isRunning)
        XCTAssertNil(f.scheduler.lastRuntimeIssue)
    }

    func testExternalStateModificationIsNotSilentlyOverwrittenByCapture() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]])
        var external = try AutoReplyStore(rootDirectory: f.root).load()
        external.nextSequence = 99
        try AutoReplyStore(rootDirectory: f.root).save(external)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]

        await f.runTicks(5)

        XCTAssertEqual(try AutoReplyStore(rootDirectory: f.root).load().nextSequence, 99)
        XCTAssertTrue(f.scheduler.realDeliveryPausedForPersistence)
        XCTAssertFalse(f.scheduler.isRunning)
        XCTAssertEqual(f.driver.discoverCallCount, 0)
        XCTAssertEqual(f.driver.captureCallCount, 0)
    }

    func testDeletedStateFileStopsBeforeDiscoveryTouchesUI() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-state-deleted-before-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(.empty)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )
        scheduler.start()
        try FileManager.default.removeItem(at: root.appendingPathComponent("state.json"))

        await scheduler.tick()

        XCTAssertFalse(scheduler.isRunning)
        XCTAssertTrue(scheduler.realDeliveryPausedForPersistence)
        XCTAssertEqual(driver.discoverCallCount, 0)
    }
    func testCurrentConversationWithoutUnreadEvidenceCannotCreateCaptureWork() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [[]]])
        f.driver.baselineCustomerCountByUID["GZC-000001"] = 3
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]

        await f.runTicks(5)

        XCTAssertEqual(f.scheduler.answeredCursor("GZC-000001"), .empty)
        XCTAssertEqual(f.driver.captureCallCount, 0)
        XCTAssertNil(f.scheduler.latestCapture)
    }

    func testCurrentConversationWithoutUnreadDoesNotRunOCRAgainBeforeTenSecondFallback() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: ["GZC-000001": [[], []]],
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        clock.value = Date(timeIntervalSince1970: 102)
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        XCTAssertEqual(f.driver.captureCallCount, 0)
    }

    func testTenSecondPollingCannotBypassUnreadRedDotGate() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: ["GZC-000001": [[], []]],
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        clock.value = Date(timeIntervalSince1970: 110)
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        XCTAssertEqual(f.driver.captureCallCount, 0)
    }

    func testUnreadRedDotIsTheOnlyCaptureAuthorization() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: ["GZC-000001": [[], []]],
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        clock.value = Date(timeIntervalSince1970: 101)
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        await f.runTicks(2)

        XCTAssertEqual(f.driver.captureCallCount, 1)
    }

    func testUnreadRedDotDuringActiveGenerationCapturesSupplementImmediately() async throws {
        let uid = "GZC-000001"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: [uid: [["A"], ["B"]]],
            generationDelayNanoseconds: 1_000_000_000,
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(3)
        XCTAssertEqual(f.scheduler.jobs.first?.state, .generating)

        clock.value = Date(timeIntervalSince1970: 102)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(4)

        XCTAssertEqual(f.driver.captureCallCount, 2)
        XCTAssertEqual(
            f.scheduler.latestCapture?.batch?.events.map(\.messageID),
            ["B"]
        )
        XCTAssertEqual(f.scheduler.jobs.last?.capture.batch?.events.map(\.messageID), ["B"])
        XCTAssertEqual(f.scheduler.jobs.count, 2, "New content is durable and queued without waiting for A delivery")
        XCTAssertEqual(f.scheduler.jobs.last?.state, .queued)
        XCTAssertTrue(f.driver.sentTexts.isEmpty)
        XCTAssertEqual(f.generator.maximumConcurrentCalls, 1)
    }

    func testCapturedSupplementIsPromotedAfterFrozenReplyCompletes() async throws {
        let uid = "GZC-000001"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: [uid: [["A"], ["B"]]],
            generationDelayNanoseconds: 80_000_000,
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(3)
        XCTAssertEqual(f.scheduler.jobs.first?.state, .generating)

        clock.value = Date(timeIntervalSince1970: 102)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(4)
        XCTAssertTrue(f.scheduler.jobs.contains { $0.capture.batch?.customerMessageIDs.contains("B") == true
            || $0.pendingSupplement?.batch?.customerMessageIDs.contains("B") == true })

        await f.runUntilCompletedJobs(2)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["B"]])
        XCTAssertEqual(f.driver.sentTexts, ["回复:A", "回复:B"])
        XCTAssertEqual(f.scheduler.jobs.map(\.state), [.completed, .completed])
    }

    func testCapturedSupplementSurvivesWhenFrozenGenerationIsExhausted() async throws {
        let uid = "GZC-000001"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-supplement-after-generation-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["A"], ["B"]]])
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: SelectivelyFailingReplyGenerator(failingUID: uid),
            store: AutoReplyStore(rootDirectory: root),
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 },
            now: { clock.value }
        )
        scheduler.start()

        for _ in 0..<20 where (scheduler.jobs.first?.retries ?? 0) == 0 {
            await scheduler.tick()
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
        clock.value = Date(timeIntervalSince1970: 102)
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        for _ in 0..<20 where scheduler.jobs.first?.pendingSupplement == nil {
            await scheduler.tick()
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
        XCTAssertEqual(
            scheduler.jobs.first?.pendingSupplement?.batch?.events.map(\.messageID),
            ["B"]
        )

        for _ in 0..<30 {
            clock.value = clock.value.addingTimeInterval(61)
            await scheduler.tick()
            try? await Task.sleep(nanoseconds: 3_000_000)
            if scheduler.jobs.first?.state == .quarantined { break }
        }

        XCTAssertEqual(scheduler.jobs.first?.state, .quarantined)
        XCTAssertEqual(scheduler.jobs.count, 2)
        let promoted = try XCTUnwrap(scheduler.jobs.dropFirst().first)
        XCTAssertEqual(promoted.capture.batch?.events.map(\.messageID), ["B"])
    }

    func testRestartPromotesSupplementAttachedToLegacyQuarantine() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-restart-supplement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .quarantined,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 3, nextAttemptAt: nil, lastError: "旧失败"
        )
        source.pendingSupplement = try makeFrozenCapture(
            uid: uid, ids: ["B"], after: source.capture.customerCursor
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        XCTAssertEqual(scheduler.jobs.map(\.state), [.failed, .queued])
        XCTAssertEqual(scheduler.jobs[1].capture.batch?.events.map(\.messageID), ["B"])
    }

    func testRestartRecoversEarliestHostedFrozenRequestAndSuppressesDuplicateBatch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-hosted-frozen-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let capture = try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty)
        let first = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .quarantined, capture: capture,
            reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 1, nextAttemptAt: nil,
            lastError: "Poll URL escaped the authorized Pinduoduo V2 origin or scope"
        )
        let duplicate = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 2, state: .quarantined, capture: capture,
            reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 1, nextAttemptAt: nil,
            lastError: "Poll URL escaped the authorized Pinduoduo V2 origin or scope"
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.jobs = [first, duplicate]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let hosted = PinduoduoV2GenerationOutboxStore(rootDirectory: root)
        for job in [first, duplicate] {
            try hosted.save(PinduoduoV2GenerationOutboxRecord(
                localJobID: job.id, customerUid: uid,
                historyVersion: "batch-\(job.id.uuidString.lowercased())",
                idempotencyKey: job.id.uuidString.lowercased(), requestJSON: Data("{}".utf8),
                files: [], messageFingerprints: [:], mediaFingerprints: [:], createdAt: Date(),
                phase: .frozen
            ))
        }

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store
        )

        XCTAssertEqual(scheduler.jobs.map(\.state), [.queued, .failed])
        XCTAssertEqual(scheduler.jobs.first?.id, first.id)
        XCTAssertTrue(scheduler.jobs[1].lastError?.contains("重复任务不会发送") == true)
        XCTAssertEqual(try store.load().jobs.map(\.state), [.queued, .failed])
    }

    func testRestartParksLegacyFrozenRequestsWithUnboundMedia() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let capture = try makeFrozenCapture(uid: uid, ids: ["followup"], after: .empty)
        let store = AutoReplyStore(rootDirectory: root)
        let hosted = PinduoduoV2GenerationOutboxStore(rootDirectory: root)
        var state = AutoReplyPersistentState.empty
        for (index, jobState) in [AutoReplyJobState.quarantined, .queued].enumerated() {
            let job = AutoReplyJob(id: UUID(), uid: uid, sequence: index + 1, state: jobState,
                capture: capture, reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
                retries: 0, nextAttemptAt: nil, lastError: nil)
            state.jobs.append(job)
            let key = job.id.uuidString.lowercased()
            let request = PinduoduoV2ReplyRequest(storeId: PinduoduoV2Configuration.storeID, customerUid: uid,
                historyVersion: "batch-\(key)", idempotencyKey: key,
                messages: [.init(id: "followup", role: .customer, text: "followup",
                    occurredAt: PinduoduoV2DateCodec.string(Date()), mediaIds: ["old-image"])],
                targetMessageIds: ["followup"], referencedMediaIds: ["old-image"], media: [], replyInstructions: "")
            try hosted.save(.init(localJobID: job.id, customerUid: uid, historyVersion: request.historyVersion,
                idempotencyKey: key, requestJSON: JSONEncoder().encode(request), files: [],
                messageFingerprints: [:], mediaFingerprints: [:], createdAt: Date(), phase: .frozen))
        }
        state.nextSequence = 2
        try store.save(state)

        let scheduler = try AutoReplyScheduler(driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store)
        XCTAssertEqual(scheduler.jobs.map(\.state), [.quarantined, .quarantined])
        for job in scheduler.jobs {
            XCTAssertTrue(job.lastError?.contains("PDD_INVALID_MEDIA_BINDING") == true)
            let record = try XCTUnwrap(hosted.load(job.id))
            XCTAssertEqual(record.phase, .failed)
            let request = try JSONDecoder().decode(PinduoduoV2ReplyRequest.self, from: record.requestJSON)
            XCTAssertEqual(request.messages.first?.mediaIds, ["old-image"], "Frozen bytes are retained for review")
        }
    }

    func testTerminalSourceBoundSupplementRequestStillPromotesAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-source-bound-supplement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .quarantined,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 3, nextAttemptAt: nil, lastError: "生成失败",
            supplementCapturePending: true
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor,
            sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["B"]]])
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.map(\.state), [.failed, .queued])
        XCTAssertEqual(scheduler.jobs[1].capture.batch?.events.map(\.messageID), ["B"])
    }

    func testRepeatedUnreadDotRefreshesButDoesNotEraseDurableSupplement() async throws {
        let uid = "GZC-000001"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: [uid: [["A"], ["B"], []]],
            generationDelayNanoseconds: 1_000_000_000,
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(3)
        clock.value = Date(timeIntervalSince1970: 102)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(4)
        clock.value = Date(timeIntervalSince1970: 104)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        await f.runTicks(4)

        XCTAssertEqual(f.driver.captureCallCount, 3)
        XCTAssertTrue(f.scheduler.jobs.contains { $0.capture.batch?.customerMessageIDs.contains("B") == true
            || $0.pendingSupplement?.batch?.customerMessageIDs.contains("B") == true })
    }

    func testReadyReplyPromotesDurableSupplementWithoutRecapturingIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-empty-duplicate-supplement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: "回复:A", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil,
            supplementCapturePending: true
        )
        source.pendingSupplement = try makeFrozenCapture(
            uid: uid, ids: ["B"], after: source.capture.customerCursor
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor,
            sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [uid: [[]]]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(scheduler.jobs[0].state, .completed)
        XCTAssertEqual(scheduler.jobs[1].capture.batch?.events.map(\.messageID), ["B"])
    }

    func testObsoleteSchedulerPreflightErrorCannotBlockReadyReplyOrSupplement() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-preflight-supplement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: "回复:A", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        source.pendingSupplement = try makeFrozenCapture(
            uid: uid, ids: ["B"], after: source.capture.customerCursor
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.preflightError = CocoaError(.fileReadUnknown)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store, now: { clock.value }
        )
        scheduler.start()

        await scheduler.tick()
        clock.value = Date(timeIntervalSince1970: 102)
        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs[0].state, .completed)
        XCTAssertEqual(scheduler.jobs[1].capture.batch?.events.map(\.messageID), ["B"])
        XCTAssertEqual(scheduler.answeredCursor(uid).count, 1)
    }

    func testSupplementCaptureErrorGetsOnlyOneImmediatePriorityAndCannotStarveReadyJobs() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-supplement-error-fairness-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let firstUID = "GZC-000001"
        let otherUID = "GZC-000002"
        var first = AutoReplyJob(
            id: UUID(), uid: firstUID, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: firstUID, ids: ["A"], after: .empty),
            reply: "回复:A", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil, supplementCapturePending: true
        )
        first.supplementCapturePending = true
        let other = AutoReplyJob(
            id: UUID(), uid: otherUID, sequence: 2, state: .ready,
            capture: try makeFrozenCapture(uid: otherUID, ids: ["X"], after: .empty),
            reply: "回复:X", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.jobs = [first, other]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: firstUID, kind: .supplement, baseCursor: first.capture.customerCursor,
            sourceJobID: first.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.captureErrorsByUID[firstUID] = CocoaError(.fileReadUnknown)
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 0), store: store
        )
        scheduler.start()

        for _ in 0..<8 where driver.sendCallCount < 2 { await scheduler.tick() }

        XCTAssertEqual(driver.sendCallCount, 2)
        XCTAssertEqual(scheduler.jobs.prefix(2).map(\.state), [.completed, .completed])
    }

    func testLegacyStagedCaptureDropsLateImageOnRestartAndKeepsNewText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let date = Date()
        let first = PDDChatMessage(id: "middlePanel_list_1796177395748", sender: .customer, content: "first",
            displayTime: nil, kind: .text, capturedAt: date)
        let old = PDDChatMessage(id: "middlePanel_list_1796095253329", sender: .customer, content: "[图片]",
            displayTime: nil, kind: .image, capturedAt: date)
        let next = PDDChatMessage(id: "middlePanel_list_1796177432546", sender: .customer, content: "followup",
            displayTime: nil, kind: .text, capturedAt: date)
        let cursor = try AutoReplyTimeline.make(messages: [first]).cursor
        let history = [first, old, next]
        let timeline = try AutoReplyTimeline.make(messages: history)
        let legacy = AutoReplyCapture(uid: uid, fullHistory: history,
            batch: try timeline.freeze(after: cursor), customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [])
        let receipts = CustomerMessageReceipts(root: root)
        try receipts.capture(legacy)
        var request = AutoReplyCaptureRequest(uid: uid, kind: .ordinary, baseCursor: cursor)
        request.stagedCapture = legacy
        request.remainingMediaMessageIDs = [old.id]
        var state = AutoReplyPersistentState.empty
        state.answeredCursors[uid] = cursor
        state.pendingCaptureRequests = [request]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        scheduler.start()
        defer { scheduler.stop() }
        for _ in 0..<8 where scheduler.jobs.isEmpty { await scheduler.tick() }
        XCTAssertTrue(driver.mediaCaptureIDs.isEmpty)
        XCTAssertEqual(scheduler.jobs.map { $0.capture.batch?.customerMessageIDs }, [[next.id]])
        XCTAssertTrue(scheduler.jobs.first?.capture.fullHistory.contains { $0.id == old.id } == true)
        XCTAssertEqual(try receipts.receipts(uid: uid)[old.id]?.closureReason, "late-history-context-only")
    }

    func testVerifiedMixedBatchIsPersistedBeforeOpeningMediaAndResumesAfterRestart() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [:])
        let messages = [
            PDDChatMessage(id: "v1", sender: .customer, content: "[视频]", displayTime: nil, kind: .video, capturedAt: Date(timeIntervalSince1970: 1)),
            PDDChatMessage(id: "v2", sender: .customer, content: "[视频]", displayTime: nil, kind: .video, capturedAt: Date(timeIntervalSince1970: 2)),
            PDDChatMessage(id: "s1", sender: .service, content: "welcome dear", displayTime: nil, kind: .text, capturedAt: Date(timeIntervalSince1970: 3)),
            PDDChatMessage(id: "i1", sender: .customer, content: "[图片]", displayTime: nil, kind: .image, capturedAt: Date(timeIntervalSince1970: 4))
        ]
        let timeline = try AutoReplyTimeline.make(messages: messages)
        f.driver.verifiedCaptures[uid] = AutoReplyCapture(uid: uid, fullHistory: messages,
            batch: try timeline.freeze(after: .empty), customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let store = AutoReplyStore(rootDirectory: f.root)

        await f.runTicks(2)
        let pending = try XCTUnwrap(store.load().pendingCaptureRequests.first)
        XCTAssertEqual(pending.remainingMediaMessageIDs, ["v1", "v2", "i1"])
        XCTAssertEqual(Set(try CustomerMessageReceipts(root: f.root).receipts(uid: uid).keys), ["v1", "v2", "i1"])
        XCTAssertTrue(f.driver.mediaCaptureIDs.isEmpty)

        f.scheduler.stop()
        let replacement = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ControlledReplyGenerator(delayNanoseconds: 0)
        let scheduler = try AutoReplyScheduler(driver: replacement, generator: generator, store: store)
        scheduler.start()
        for _ in 0..<8 where replacement.mediaCaptureIDs.count < 3 { await scheduler.tick() }

        XCTAssertEqual(replacement.mediaCaptureIDs, ["v1", "v2", "i1"])
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.first?.expectedMessageIDs, ["v1", "v2"])
        XCTAssertEqual(scheduler.pendingVideoBatchesSnapshot.first?.capture.batch?.customerMessageIDs, ["v1", "v2", "i1"])
        await scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "v2", phase: .readyForGeneration, attachment: videoAttachment(messageID: "v2")
        ))
        XCTAssertTrue(scheduler.jobs.isEmpty)
        await scheduler.receiveVideoTransferEvent(.init(
            uid: uid, messageID: "v1", phase: .readyForGeneration, attachment: videoAttachment(messageID: "v1")
        ))
        XCTAssertEqual(scheduler.jobs.count, 1)
        XCTAssertEqual(scheduler.jobs.first?.videoAttachments.map(\.messageID), ["v1", "v2"])
        XCTAssertEqual(scheduler.jobs.first?.capture.imageAttachments.map(\.messageID), ["i1"])
        for _ in 0..<8 where generator.targetIDs.isEmpty {
            await scheduler.tick()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(generator.targetIDs, [["v1", "v2", "i1"]])
    }

    func testOrdinaryCaptureFailureDefersDurablyWithoutStarvingOtherUID() async throws {
        let firstUID = "GZC-000001"
        let otherUID = "GZC-000002"
        let f = try SchedulerFixture(capturesByUID: [otherUID: [["B"]]])
        f.driver.captureErrorsByUID[firstUID] = CocoaError(.fileReadUnknown)
        f.driver.discoveries = [
            .init(uid: firstUID, hasUnreadEvidence: true),
            .init(uid: otherUID, hasUnreadEvidence: true)
        ]

        await f.runTicks(8)

        XCTAssertEqual(f.driver.captureCallCountByUID[firstUID], 2)
        XCTAssertEqual(f.driver.captureCallCountByUID[otherUID], 2) // initial plus mandatory post-send check
        XCTAssertTrue(f.scheduler.jobs.contains {
            $0.uid == otherUID && $0.capture.batch?.events.map(\.messageID) == ["B"]
        })
        let pending = try AutoReplyStore(rootDirectory: f.root).load().pendingCaptureRequests
        XCTAssertEqual(pending.map(\.uid), [firstUID])
        XCTAssertNotNil(pending.first?.nextAttemptAt)
    }

    func testRestartPromotionDeletesLegacyDuplicateSupplementRequest() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-restart-duplicate-request-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .quarantined,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 3, nextAttemptAt: nil, lastError: "旧失败", supplementCapturePending: true
        )
        source.pendingSupplement = try makeFrozenCapture(
            uid: uid, ids: ["B"], after: source.capture.customerCursor
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor,
            sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["B"]]])
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(driver.captureCallCount, 0)
    }

    func testInflightDuplicateSupplementCannotPromoteBAgainAfterReconciliationPromotesIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-inflight-duplicate-supplement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["previous-0"], after: .empty),
            reply: "回复:A", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil, supplementCapturePending: true
        )
        source.pendingSupplement = try makeFrozenCapture(
            uid: uid, ids: ["B"], after: source.capture.customerCursor
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor,
            sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["B"]]])
        driver.serviceMessageIDsByUID[uid] = ["service-a"]
        driver.serviceMessageContentsByID["service-a"] = "回复:A"
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        await scheduler.tick()

        XCTAssertEqual(scheduler.jobs.count, 2)
        XCTAssertEqual(scheduler.jobs[0].state, .completed)
        XCTAssertEqual(scheduler.jobs[1].capture.batch?.events.filter { $0.messageID == "B" }.count, 1)
        XCTAssertEqual(driver.sentTexts, ["回复:A"], "A ready answer must send without being combined into a new reply")
    }

    func testReadyReplyPromotesFrozenSupplementBeforeObsoleteCaptureRequest() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-inflight-supplement-superset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        var source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["previous-0"], after: .empty),
            reply: "回复:A", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil, supplementCapturePending: true
        )
        source.pendingSupplement = try makeFrozenCapture(
            uid: uid, ids: ["B"], after: source.capture.customerCursor
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 1
        state.jobs = [source]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor,
            sourceJobID: source.id
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["B", "C"]]])
        driver.serviceMessageIDsByUID[uid] = ["service-a"]
        driver.serviceMessageContentsByID["service-a"] = "回复:A"
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        for _ in 0..<6 where driver.captureCallCount == 0 { await scheduler.tick() }

        XCTAssertTrue(scheduler.jobs.contains { $0.capture.batch?.customerMessageIDs.contains("B") == true })
        XCTAssertTrue(scheduler.jobs.contains { $0.capture.batch?.customerMessageIDs.contains("C") == true
            || $0.pendingSupplement?.batch?.customerMessageIDs.contains("C") == true })
        XCTAssertEqual(driver.captureCallCount, 1)
    }

    func testLegacyNilSourceSupplementResolvesByFrozenBaseCursorNotCurrentActiveJob() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-legacy-source-resolution-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let source = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .failed,
            capture: try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty),
            reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 3, nextAttemptAt: nil, lastError: "旧失败", supplementCapturePending: true
        )
        let active = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 2, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: ["B"], after: source.capture.customerCursor),
            reply: "回复:B", deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.jobs = [source, active]
        state.pendingCaptureRequests = [AutoReplyCaptureRequest(
            uid: uid, kind: .supplement, baseCursor: source.capture.customerCursor
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["C"]]])
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000_000),
            store: store
        )
        scheduler.start()

        for _ in 0..<6 where scheduler.jobs.count < 3 { await scheduler.tick() }

        XCTAssertEqual(scheduler.jobs.count, 3)
        XCTAssertNil(scheduler.jobs[1].pendingSupplement)
        if scheduler.jobs.count == 3 {
            XCTAssertEqual(scheduler.jobs[2].capture.batch?.events.map(\.messageID), ["C"])
        }
    }

    func testAXNotificationCannotBypassUnreadRedDotGate() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: ["GZC-000001": [[], [], []]],
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        clock.value = Date(timeIntervalSince1970: 101)
        f.scheduler.requestAXRefresh()
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        clock.value = Date(timeIntervalSince1970: 101.21)
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: false)]
        await f.runTicks(2)

        XCTAssertEqual(f.driver.captureCallCount, 0)
    }

    func testCaptureNormalizationPreservesOCRDiagnostic() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [[]]])
        f.driver.ocrDiagnosticByUID["GZC-000001"] = "OCR 已读取 2 条可见气泡"
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]

        await f.runTicks(5)

        XCTAssertEqual(f.scheduler.latestCapture?.ocrDiagnostic, "OCR 已读取 2 条可见气泡")
    }

    func testCompletedReplyCapturesTailWithoutNewUnreadDot() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"], ["B", "C"], []]])
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.driver.deliveryResults = [.sent(serviceMessageID: "s1"), .sent(serviceMessageID: "s2")]

        await f.runUntilCompletedJobs(1)
        await f.runTicks(20)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["B", "C"]])
        XCTAssertEqual(f.driver.sentTexts.count, 2)
        XCTAssertEqual(f.driver.captureCallCount, 3)
    }

    func testAppendedBCDoesNotCancelReadyReplyForA() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"], ["B", "C"], []]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .sent(serviceMessageID: "service-a"),
            .sent(serviceMessageID: "service-bc")
        ]

        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.generator.targetIDs, [["A"]])
        XCTAssertEqual(f.driver.sentTexts, ["回复:A"])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()
        await f.runUntilCompletedJobs(2)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["B", "C"]])
        XCTAssertEqual(f.driver.sentTexts, ["回复:A", "回复:B,C"])
        XCTAssertEqual(f.scheduler.jobs.map(\.state), [.completed, .completed])
    }

    func testCustomerTailIsQueuedAfterItsUnreadDotIsDiscovered() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"], ["B"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .sent(serviceMessageID: "service-a"),
            .sent(serviceMessageID: "service-b")
        ]

        await f.runUntilCompletedJobs(1)
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()
        await f.runUntilCompletedJobs(2)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["B"]])
        XCTAssertEqual(f.driver.sentTexts, ["回复:A", "回复:B"])
        XCTAssertEqual(f.scheduler.jobs.map(\.state), [.completed, .completed])
    }

    func testEmptyStaleCaptureCannotRegressAnsweredCursorAfterConfirmedSend() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"], []]])
        f.driver.baselineCustomerCountByUID["GZC-000001"] = 0
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.driver.deliveryResults = [.sent(serviceMessageID: "service-a")]

        await f.runUntilCompletedJobs(1)
        await f.runTicks(3)

        XCTAssertEqual(f.scheduler.answeredCursor("GZC-000001").count, 1)
    }

    func testImageOnlyDiscoveryProducesNoJob() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [[]]])
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]

        await f.runTicks(5)

        XCTAssertTrue(f.scheduler.jobs.isEmpty)
        XCTAssertTrue(f.generator.targetIDs.isEmpty)
    }

    func testInitialBaselineAdvancesCursorWithoutCreatingReplyJob() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [[]]])
        f.driver.baselineCustomerCountByUID["GZC-000001"] = 3
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]

        await f.runTicks(5)

        XCTAssertEqual(f.scheduler.answeredCursor("GZC-000001").count, 3)
        XCTAssertTrue(f.scheduler.jobs.isEmpty)
    }

    func testUnexpectedHumanServiceMessageDoesNotBlockAutomaticReply() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"]]])
        f.driver.unexpectedServiceMessageIDsByUID["GZC-000001"] = ["human-service-1"]
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]

        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(f.driver.sentTexts, ["回复:A"])
        XCTAssertEqual(f.scheduler.answeredCursor("GZC-000001").count, 1)
    }

    func testCustomerCursorChangeRecapturesTailWithoutWaitingForFreshUnread() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"], ["A", "B", "C"]]])
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .failedBeforeSend("客户消息游标已变化"),
            .sent(serviceMessageID: "service-new")
        ]

        await f.runTicks(20)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["A", "B", "C"]])
        XCTAssertEqual(f.driver.sendCallCount, 2)
        XCTAssertEqual(f.scheduler.jobs.map(\.state), [.failed, .completed])

        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()
        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["A", "B", "C"]])
        XCTAssertEqual(f.driver.sendCallCount, 2)
        XCTAssertEqual(f.scheduler.jobs.first?.state, .failed)
        XCTAssertEqual(f.scheduler.jobs.first?.retries, 0)
    }

    func testUIDMismatchBeforeSendRetriesInsteadOfCompletingAsUncertain() async throws {
        let uid = "PDD-NAME-a1366828d04c70214f9fcb06"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]], now: { clock.value })
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .failedBeforeSend("写入前 UID 不匹配"),
            .sent(serviceMessageID: "service-after-retry")
        ]

        await f.runTicks(12)

        XCTAssertEqual(f.driver.sendCallCount, 1)
        XCTAssertEqual(f.scheduler.jobs.first?.state, .ready)
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .notSent)
        XCTAssertFalse(f.scheduler.jobs.first?.sendWasInvoked == true)
        XCTAssertEqual(
            f.scheduler.jobs.first?.lastError,
            "写入前 UID 不匹配；发送动作尚未执行，将继续重试"
        )
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 0)

        clock.value = Date(timeIntervalSince1970: 106)
        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.driver.sendCallCount, 2)
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .sent)
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
    }

    func testRepeatedUIDMismatchRetainsUnsentReplyAndAllowsNewCustomerToContinue() async throws {
        let blockedUID = "PDD-NAME-blocked"
        let nextUID = "PDD-NAME-next"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(
            capturesByUID: [blockedUID: [["A"]], nextUID: [["B"]]],
            now: { clock.value }
        )
        f.driver.discoveries = [.init(uid: blockedUID, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .failedBeforeSend("写入前 UID 不匹配"),
            .failedBeforeSend("写入前 UID 不匹配")
        ]

        await f.runTicks(12)
        clock.value = Date(timeIntervalSince1970: 106)
        await f.runTicks(12)

        XCTAssertEqual(f.scheduler.jobs.first?.state, .ready)
        XCTAssertEqual(f.scheduler.jobs.first?.stageAttempt, 2)
        XCTAssertEqual(f.scheduler.answeredCursor(blockedUID), .empty)
        XCTAssertTrue(f.scheduler.isRunning)

        f.driver.discoveries = [.init(uid: nextUID, hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()
        await f.runUntilCompletedJobs(1)

        XCTAssertTrue(f.scheduler.jobs.contains {
            $0.uid == nextUID && $0.state == .completed && $0.deliveryOutcome == .sent
        })
    }

    func testExhaustedNicknameFallbackRetainsCurrentBatchForRetry() async throws {
        let uid = "PDD-NAME-masked"
        let f = try SchedulerFixture(capturesByUID: [uid: [["middlePanel_list_target"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .discardedBeforeSend("当前列表前两个同昵称会话均不包含目标消息")
        ]

        await f.runTicks(20)

        XCTAssertEqual(f.driver.sendCallCount, 1)
        XCTAssertEqual(f.driver.sentExpectedCustomerMessageIDs, [["middlePanel_list_target"]])
        XCTAssertEqual(f.scheduler.jobs.first?.state, .ready)
        XCTAssertEqual(f.scheduler.jobs.first?.stageAttempt, 1)
        XCTAssertEqual(f.scheduler.answeredCursor(uid), .empty)
        XCTAssertTrue(f.scheduler.isRunning)
    }

    func testUnsentLookupRetriesAfterBackoffAndAdvancesOnlyAfterSuccessfulDelivery() async throws {
        let uid = "PDD-NAME-ocr"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [uid: [["ocr-provisional-temp"]]], now: { clock.value })
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [.failedBeforeSend("目标消息暂未核对成功"),
            .failedBeforeSend("目标消息暂未核对成功"), .sent(serviceMessageID: "delivered")]
        await f.runTicks(12)
        XCTAssertEqual(f.scheduler.answeredCursor(uid), .empty)
        clock.value = Date(timeIntervalSince1970: 106)
        await f.runTicks(12)
        XCTAssertEqual(f.scheduler.answeredCursor(uid), .empty)
        XCTAssertEqual(f.driver.sendCallCount, 2)
        XCTAssertEqual(f.scheduler.jobs[0].state, .ready)
        clock.value = Date(timeIntervalSince1970: 122)
        await f.runUntilCompletedJobs(1)
        XCTAssertEqual(f.driver.sendCallCount, 3)
        XCTAssertEqual(f.scheduler.jobs[0].deliveryOutcome, .sent)
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
    }

    func testRestartedSchedulerUsesPersistedKnownServiceIDsToQuarantineHumanReply() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-restart-service-safety", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let previous = PDDChatMessage(
            id: "previous-0", sender: .customer, content: "previous-0",
            displayTime: "09:00", kind: .text,
            capturedAt: Date(timeIntervalSince1970: 1_776_000_000)
        )
        var persisted = AutoReplyPersistentState.empty
        persisted.answeredCursors[uid] = try AutoReplyTimeline.make(messages: [previous]).cursor
        persisted.baselinedUIDs = [uid]
        persisted.knownServiceMessageIDsByUID[uid] = ["service-known"]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(persisted)
        let driver = ControlledAutoReplyDriver(capturesByUID: [uid: [["B"]]])
        driver.serviceMessageIDsByUID[uid] = ["service-known", "service-human"]
        driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 1_000_000),
            store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }
        )
        scheduler.start()

        for _ in 0..<50 {
            await scheduler.tick()
            if scheduler.jobs.first?.state == .completed { break }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }

        XCTAssertEqual(scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(try store.load().knownServiceMessageIDsByUID[uid], ["service-known", "service-human"])
    }

    func testUncertainDeliveryCompletesUncertainAdvancesCursorAndKeepsRunning() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"]]])
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.driver.deliveryResults = [.uncertain("timeout")]

        await f.runTicks(20)

        XCTAssertEqual(f.driver.sendCallCount, 1)
        XCTAssertEqual(f.scheduler.answeredCursor("GZC-000001").count, 1)
        XCTAssertEqual(f.scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .uncertain)
        XCTAssertEqual(f.scheduler.jobs.first?.lastError, "timeout")
    }

    func testUncertainDeliveryContinuesWithLaterCustomerTail() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"], ["B"]]])
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.driver.deliveryResults = [.uncertain("timeout")]
        await f.runUntilCompletedJobs(1)
        f.driver.discoveries = [.init(uid: "GZC-000001", hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()
        await f.runUntilCompletedJobs(2)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["B"]])
        XCTAssertEqual(f.driver.sendCallCount, 2)
        XCTAssertEqual(f.scheduler.jobs.map(\.state), [.completed, .completed])
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .uncertain)
    }

    func testSchedulerLeavesFinalVisibleReplyValidationToSender() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["ocr-customer-100"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.preflightMessagesByUID[uid] = [
            PDDChatMessage(
                id: "ocr-customer-100", sender: .customer, content: "ocr-customer-100",
                displayTime: "10:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_000)
            ),
            PDDChatMessage(
                id: "ocr-service-101", sender: .service,
                content: "回复:ocr-customer-100", displayTime: "10:01", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_001)
            )
        ]

        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.driver.preflightCallCount, 0)
        XCTAssertEqual(f.driver.sendCallCount, 1)
        XCTAssertEqual(f.scheduler.jobs.first?.confirmedServiceMessageID, "service-1")
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
    }

    func testObsoleteInvalidPreflightCannotBlockSenderValidatedDelivery() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.preflightError = AutoReplyTimelineError.invalidPrefix

        await f.runTicks(10)

        XCTAssertEqual(f.scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
        XCTAssertEqual(f.driver.preflightCallCount, 0)
        XCTAssertEqual(f.driver.sendCallCount, 1)
    }

    func testObsoletePreflightRuntimeErrorCannotParkReadyRevision() async throws {
        let uid = "GZC-000001"
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]], now: { clock.value })
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.preflightError = CocoaError(.fileReadUnknown)

        await f.runTicks(8)
        clock.value = Date(timeIntervalSince1970: 102)
        await f.runTicks(8)

        XCTAssertEqual(f.scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(f.scheduler.jobs.first?.stageAttempt, 0)
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
        XCTAssertEqual(f.driver.preflightCallCount, 0)
        XCTAssertEqual(f.driver.sendCallCount, 1)
    }

    func testPendingCaptureRunsBeforeIdleDeliveryReconciliation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = PDDConversationLocator(nickname: "A***")
        let uid = PDDConversationKey.make(locator: locator)
        let newUID = "GZC-000002"
        let capture = try schedulingCapture(uid: uid, ids: ["old"], after: 0)
        let uncertain = AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: capture, reply: "old reply", deliveryOutcome: .uncertain,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: Date(timeIntervalSince1970: 100),
            lastError: "delivery unconfirmed")
        var state = AutoReplyPersistentState.empty
        state.jobs = [uncertain]; state.nextSequence = 1
        state.pendingCaptureRequests = [.init(uid: newUID, kind: .ordinary, baseCursor: .empty)]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [newUID: [["new"]]])
        driver.supportsTextDeliveryTracking = true
        driver.visibleLocators = [locator]
        let scheduler = try AutoReplyScheduler(driver: driver, generator: ActiveDeliveryOrderingGenerator(),
            store: store, now: { Date(timeIntervalSince1970: 100) })
        scheduler.start()
        defer { scheduler.stop() }

        await scheduler.tick()

        XCTAssertEqual(driver.captureCallCount, 1)
        XCTAssertEqual(driver.reconciliationCalls, 0)
    }

    func testTrackedUncertainDeliveryIsReconciledWithoutAnotherSend() async throws {
        let locator = PDDConversationLocator(nickname: "A***")
        let uid = PDDConversationKey.make(locator: locator)
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]], now: { clock.value })
        defer { f.scheduler.stop() }
        f.driver.supportsTextDeliveryTracking = true
        f.driver.visibleLocators = [locator]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [.uncertain("click outcome unknown")]
        await f.runUntilCompletedJobs(1)
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .uncertain)
        f.driver.reconciliationResults = [.sent(serviceMessageID: "middlePanel_list_confirmed")]
        clock.value += 20
        await f.runTicks(20)
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .sent)
        XCTAssertEqual(f.driver.sendCallCount, 1)
        XCTAssertEqual(f.driver.reconciliationCalls, 1)
        XCTAssertNotNil(try CustomerMessageReceipts(root: f.root).receipts(uid: uid)["A"]?.replySentAt)
    }

    func testUncertainDeliveryDoesNotBlockLaterGenerationOrSendForSameCustomer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "customer"
        let earlierCapture = try schedulingCapture(uid: uid, ids: ["A"], after: 0)
        let laterCapture = try schedulingCapture(uid: uid, ids: ["A", "B"], after: 1)
        let earlier = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .completed, capture: earlierCapture,
            reply: "possibly sent reply", deliveryOutcome: .uncertain,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "send result requires verification"
        )
        let later = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 2, state: .queued, capture: laterCapture,
            reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil
        )
        var state = AutoReplyPersistentState.empty
        state.jobs = [earlier, later]
        state.answeredCursors[uid] = earlierCapture.batch?.endCursor
        state.nextSequence = 2
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let generator = ActiveDeliveryOrderingGenerator()
        let scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store)
        scheduler.start()
        defer { scheduler.stop() }

        for _ in 0..<100 {
            await scheduler.tick()
            if scheduler.jobs.first(where: { $0.sequence == 2 })?.state == .completed { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(generator.captures.count, 1)
        XCTAssertEqual(generator.captures.first?.batch?.customerMessageIDs, ["B"])
        XCTAssertTrue(generator.captures.first?.pendingReplyDrafts?.contains {
            $0.jobID == earlier.id && $0.text == "possibly sent reply"
        } == true)
        XCTAssertEqual(scheduler.jobs.first(where: { $0.id == earlier.id })?.deliveryOutcome, .uncertain)
        XCTAssertEqual(scheduler.jobs.first(where: { $0.id == later.id })?.deliveryOutcome, .sent)
        XCTAssertEqual(driver.sentTexts, ["reply:B"])
    }

    func testReconciledHostedDeliveryEnqueuesVerifiedDeliveryEvent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = PDDConversationLocator(nickname: "A***")
        let uid = PDDConversationKey.make(locator: locator)
        let capture = try schedulingCapture(uid: uid, ids: ["A"], after: 0)
        let receipt = PinduoduoV2GenerationReceipt(
            jobId: "hosted-job", platform: "pinduoduo", storeId: "pinduoduo-default",
            customerUid: uid, historyVersion: "history-v1", resultDigest: String(repeating: "a", count: 64)
        )
        let uncertain = AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .completed, capture: capture,
            reply: "confirmed reply", deliveryOutcome: .uncertain,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: Date(timeIntervalSince1970: 100),
            lastError: "send result requires verification", hostedGeneration: receipt
        )
        var state = AutoReplyPersistentState.empty
        state.jobs = [uncertain]
        state.nextSequence = 1
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        driver.supportsTextDeliveryTracking = true
        driver.visibleLocators = [locator]
        driver.reconciliationResults = [.sent(serviceMessageID: "middlePanel_list_confirmed")]
        let recorder = DeliveryRecorderSpy()
        let scheduler = try AutoReplyScheduler(
            driver: driver, generator: ActiveDeliveryOrderingGenerator(),
            hostedDeliveryRecorder: recorder, store: store,
            now: { Date(timeIntervalSince1970: 100) }
        )
        scheduler.start()
        defer { scheduler.stop() }

        for _ in 0..<100 {
            await scheduler.tick()
            if !recorder.verifiedSends.isEmpty { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .sent)
        XCTAssertEqual(recorder.verifiedSends.count, 1)
        XCTAssertEqual(recorder.verifiedSends.first?.receipt, receipt)
        XCTAssertEqual(recorder.verifiedSends.first?.text, "confirmed reply")
        XCTAssertEqual(recorder.verifiedSends.first?.serviceMessageID, "middlePanel_list_confirmed")
    }

    func testTrackedPreSendCancellationRetainsReplyWithoutAdvancingCustomer() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]])
        defer { f.scheduler.stop() }
        f.driver.supportsTextDeliveryTracking = true
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.sendError = CancellationError()
        await f.runTicks(12)
        let work = try XCTUnwrap(f.scheduler.jobs.first)
        XCTAssertEqual(work.state, .ready)
        XCTAssertEqual(work.deliveryOutcome, .notSent)
        XCTAssertFalse(work.sendWasInvoked)
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 0)
        XCTAssertEqual(f.driver.sendCallCount, 1)
        XCTAssertNotNil(work.reply)
        XCTAssertNotNil(work.nextAttemptAt)
        XCTAssertEqual(try PDDTextDeliveryAttemptStore(root: f.root).load(work.id)?.stage, .prepared)
    }

    func testSendRuntimeErrorAfterInvocationCompletesUncertainAndNeverRetries() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.sendError = CocoaError(.fileWriteUnknown)

        await f.runTicks(12)

        XCTAssertEqual(f.scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(f.scheduler.jobs.first?.deliveryOutcome, .uncertain)
        XCTAssertTrue(f.scheduler.jobs.first?.sendWasInvoked == true)
        XCTAssertNotNil(f.scheduler.jobs.first?.durableAttemptOperationID)
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
        XCTAssertEqual(f.driver.sendCallCount, 1)
    }

    func testPreflightServiceBubbleNeverSuppressesAutomaticReply() async throws {
        let uid = "GZC-000001"
        let firstID = "middlePanel_list_100"
        let f = try SchedulerFixture(capturesByUID: [uid: [[firstID]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.preflightMessagesByUID[uid] = [
            PDDChatMessage(
                id: firstID, sender: .customer, content: firstID,
                displayTime: "10:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_000)
            ),
            PDDChatMessage(
                id: "middlePanel_list_101", sender: .service, content: "人工已回复",
                displayTime: "10:01", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_001)
            ),
            PDDChatMessage(
                id: "middlePanel_list_102", sender: .customer, content: "later",
                displayTime: "10:02", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_002)
            )
        ]

        await f.runUntilCompletedJobs(1)

        XCTAssertEqual(f.scheduler.jobs.first?.state, .completed)
        XCTAssertEqual(f.driver.sentTexts, ["回复:\(firstID)"])
        XCTAssertEqual(f.scheduler.answeredCursor(uid).count, 1)
    }

    func testDelayedEarlierAutomaticReplyDoesNotSuppressNewerCustomerBatch() async throws {
        let uid = "GZC-000001"
        let f = try SchedulerFixture(capturesByUID: [uid: [["A"], ["B", "C"]]])
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.driver.deliveryResults = [
            .sent(serviceMessageID: "ax-send-for-a"),
            .sent(serviceMessageID: "ax-send-for-bc")
        ]

        await f.runUntilCompletedJobs(1)

        f.driver.preflightMessagesByUID[uid] = [
            PDDChatMessage(
                id: "previous-0", sender: .customer, content: "previous-0",
                displayTime: "09:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_000)
            ),
            PDDChatMessage(
                id: "B", sender: .customer, content: "B",
                displayTime: "10:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_001)
            ),
            PDDChatMessage(
                id: "C", sender: .customer, content: "C",
                displayTime: "10:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_002)
            ),
            PDDChatMessage(
                id: "ocr-delayed-reply-for-a", sender: .service, content: "回复:A",
                displayTime: "10:03", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_003)
            )
        ]
        f.driver.discoveries = [.init(uid: uid, hasUnreadEvidence: true)]
        f.scheduler.requestAXRefresh()

        await f.runUntilCompletedJobs(2)

        XCTAssertEqual(f.generator.targetIDs, [["A"], ["B", "C"]])
        XCTAssertEqual(f.driver.sentTexts, ["回复:A", "回复:B,C"])
        XCTAssertEqual(f.driver.sendCallCount, 2)
        XCTAssertEqual(f.scheduler.jobs.count, 2, "同一客户批次不能因旧回复气泡而无限重建")
    }

    func testRestartMigratesLegacyQuarantineToNonBlockingFailure() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-quarantine-cursor-repair", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let first = PDDChatMessage(
            id: "middlePanel_list_100", sender: .customer, content: "first",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let later = PDDChatMessage(
            id: "middlePanel_list_102", sender: .customer, content: "later",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let firstTimeline = try AutoReplyTimeline.make(messages: [first])
        let fullTimeline = try AutoReplyTimeline.make(messages: [first, later])
        let batch = try XCTUnwrap(try firstTimeline.freeze(after: .empty))
        let capture = AutoReplyCapture(
            uid: uid, fullHistory: [first, later], batch: batch,
            customerCursor: fullTimeline.cursor, unexpectedServiceMessageIDs: ["middlePanel_list_101"]
        )
        var persisted = AutoReplyPersistentState.empty
        persisted.nextSequence = 1
        persisted.answeredCursors[uid] = fullTimeline.cursor
        persisted.jobs = [AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .quarantined,
            capture: capture, reply: "reply", deliveryOutcome: nil,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "发送前检测到未确认的人工客服消息"
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(persisted)

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        XCTAssertEqual(scheduler.answeredCursor(uid), batch.endCursor)
        XCTAssertEqual(try store.load().answeredCursors[uid], batch.endCursor)
        XCTAssertEqual(scheduler.jobs.first?.state, .failed)
    }

    func testRestartRollsBackCursorForLatestPrefixChangedFailureSoItCanBeRecaptured() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-prefix-change-cursor-repair", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let previous = PDDChatMessage(
            id: "previous", sender: .customer, content: "previous",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let missed = PDDChatMessage(
            id: "missed", sender: .customer, content: "missed",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let previousTimeline = try AutoReplyTimeline.make(messages: [previous])
        let fullTimeline = try AutoReplyTimeline.make(messages: [previous, missed])
        let batch = try XCTUnwrap(fullTimeline.freeze(after: previousTimeline.cursor))
        let capture = AutoReplyCapture(
            uid: uid, fullHistory: [previous, missed], batch: batch,
            customerCursor: fullTimeline.cursor, unexpectedServiceMessageIDs: []
        )
        var persisted = AutoReplyPersistentState.empty
        persisted.nextSequence = 1
        persisted.answeredCursors[uid] = AutoReplyCursor(
            count: 3, digest: String(repeating: "e", count: 64)
        )
        persisted.jobs = [AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .failed,
            capture: capture, reply: "reply", deliveryOutcome: .notSent,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "客户消息前缀已变化"
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(persisted)

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        XCTAssertEqual(scheduler.answeredCursor(uid), batch.startCursor)
        XCTAssertEqual(try store.load().answeredCursors[uid], batch.startCursor)
    }

    func testRestartRequeuesLegacyFalseUncertainUIDMismatchWithoutLosingBatch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-false-uncertain-repair", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "PDD-NAME-a1366828d04c70214f9fcb06"
        let capture = try makeFrozenCapture(uid: uid, ids: ["A"], after: .empty)
        let batch = try XCTUnwrap(capture.batch)
        var persisted = AutoReplyPersistentState.empty
        persisted.nextSequence = 1
        persisted.answeredCursors[uid] = batch.endCursor
        persisted.jobs = [AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .completed,
            capture: capture, reply: "reply", deliveryOutcome: .uncertain,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "写入前 UID 不匹配", sendWasInvoked: true
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(persisted)

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        XCTAssertEqual(scheduler.jobs.first?.state, .ready)
        XCTAssertEqual(scheduler.jobs.first?.deliveryOutcome, .notSent)
        XCTAssertFalse(scheduler.jobs.first?.sendWasInvoked == true)
        XCTAssertEqual(scheduler.answeredCursor(uid), batch.startCursor)
        XCTAssertEqual(try store.load().answeredCursors[uid], batch.startCursor)
    }

    func testRestartMigratesLegacyUncertainJobAndAdvancesPastItsBatch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-uncertain-migration", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let message = PDDChatMessage(
            id: "middlePanel_list_100", sender: .customer, content: "first",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let timeline = try AutoReplyTimeline.make(messages: [message])
        let batch = try XCTUnwrap(try timeline.freeze(after: .empty))
        let capture = AutoReplyCapture(
            uid: uid, fullHistory: [message], batch: batch,
            customerCursor: timeline.cursor, unexpectedServiceMessageIDs: []
        )
        var persisted = AutoReplyPersistentState.empty
        persisted.nextSequence = 1
        persisted.jobs = [AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .uncertain,
            capture: capture, reply: "reply", deliveryOutcome: .uncertain,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "发送结果待验证"
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(persisted)

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        XCTAssertEqual(scheduler.jobs.first?.state, .failed)
        XCTAssertEqual(scheduler.answeredCursor(uid), batch.endCursor)
        XCTAssertEqual(try store.load().answeredCursors[uid], batch.endCursor)
    }

    func testRestartRequeuesBatchSkippedByLegacyUnknownDraftGate() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-unknown-draft-migration", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uid = "GZC-000001"
        let first = PDDChatMessage(
            id: "middlePanel_list_100", sender: .customer, content: "first",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let later = PDDChatMessage(
            id: "middlePanel_list_101", sender: .customer, content: "later",
            displayTime: nil, kind: .text, capturedAt: Date()
        )
        let start = try AutoReplyTimeline.make(messages: [first]).cursor
        let timeline = try AutoReplyTimeline.make(messages: [first, later])
        let batch = try XCTUnwrap(try timeline.freeze(after: start))
        let capture = AutoReplyCapture(
            uid: uid, fullHistory: [first, later], batch: batch,
            customerCursor: timeline.cursor, unexpectedServiceMessageIDs: []
        )
        var persisted = AutoReplyPersistentState.empty
        persisted.nextSequence = 1
        persisted.answeredCursors[uid] = batch.endCursor
        persisted.jobs = [AutoReplyJob(
            id: UUID(), uid: uid, sequence: 1, state: .failed,
            capture: capture, reply: "reply", deliveryOutcome: .notSent,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: "输入区存在未知草稿；已跳过当前批次并继续"
        )]
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(persisted)

        let scheduler = try AutoReplyScheduler(
            driver: ControlledAutoReplyDriver(capturesByUID: [:]),
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store
        )

        XCTAssertEqual(scheduler.answeredCursor(uid), batch.startCursor)
        XCTAssertEqual(try store.load().answeredCursors[uid], batch.startCursor)
    }

    func testTwoUIDsGenerateConcurrentlyButUIOperationsStaySerialized() async throws {
        let f = try SchedulerFixture(capturesByUID: [
            "GZC-000001": [["A"]],
            "GZC-000002": [["B"]]
        ], generationDelayNanoseconds: 40_000_000)
        f.driver.discoveries = [
            .init(uid: "GZC-000001", hasUnreadEvidence: true),
            .init(uid: "GZC-000002", hasUnreadEvidence: true)
        ]

        await f.runUntilCompletedJobs(2)

        XCTAssertGreaterThanOrEqual(f.generator.maximumConcurrentCalls, 2)
        XCTAssertEqual(f.driver.maximumConcurrentUICalls, 1)
    }

    func testStopPreventsDiscoveryAndDelivery() async throws {
        let f = try SchedulerFixture(capturesByUID: ["GZC-000001": [["A"]]])
        f.scheduler.stop()

        await f.runTicks(3)

        XCTAssertEqual(f.driver.discoverCallCount, 0)
        XCTAssertTrue(f.driver.sentTexts.isEmpty)
    }

    func testHangingDiscoveryTimesOutWithoutHoldingTickForever() async throws {
        let f = try SchedulerFixture(
            capturesByUID: [:], uiOperationTimeout: .milliseconds(30)
        )
        f.driver.discoverNeverReturns = true
        let started = Date()

        await f.scheduler.tick()

        XCTAssertLessThan(Date().timeIntervalSince(started), 0.3)
        XCTAssertTrue(f.scheduler.lastRuntimeIssue?.contains("超时") == true)
    }

    func testStopSynchronouslyRevokesLeaseOwnedByHangingDiscovery() async throws {
        let f = try SchedulerFixture(
            capturesByUID: [:], uiOperationTimeout: .seconds(10)
        )
        f.driver.discoverNeverReturns = true
        let tick = Task { await f.scheduler.tick() }
        for _ in 0..<100 where f.driver.latestLease == nil {
            await Task.yield()
        }
        let lease = try XCTUnwrap(f.driver.latestLease)

        f.scheduler.stop()

        XCTAssertThrowsError(try lease.validate())
        tick.cancel()
        _ = await tick.result
    }

    func testObsoletePerUIDPreflightFailuresCannotBlockEitherCustomer() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
        let f = try SchedulerFixture(capturesByUID: [
            "GZC-000001": [["A"]],
            "GZC-000002": [["B"]]
        ], uiOperationTimeout: .milliseconds(100), now: { clock.value })
        f.driver.discoveries = [
            .init(uid: "GZC-000001", hasUnreadEvidence: true),
            .init(uid: "GZC-000002", hasUnreadEvidence: true)
        ]
        f.driver.preflightErrorsByUID["GZC-000001"] = CocoaError(.fileReadUnknown)

        await f.runTicks(40)
        clock.value = Date(timeIntervalSince1970: 102)
        await f.runTicks(40)

        XCTAssertEqual(f.scheduler.jobs.first(where: { $0.uid == "GZC-000001" })?.state, .completed)
        XCTAssertEqual(f.scheduler.jobs.first(where: { $0.uid == "GZC-000001" })?.stageAttempt, 0)
        XCTAssertEqual(f.scheduler.jobs.first(where: { $0.uid == "GZC-000002" })?.state, .completed)
        XCTAssertEqual(f.driver.preflightCallCount, 0)
    }

    func testAXNotificationForcesImmediateDiscoveryAndTwoBoundedRetries() async throws {
        let clock = SchedulerTestClock(Date(timeIntervalSince1970: 1_777_000_000))
        let f = try SchedulerFixture(capturesByUID: [:], now: { clock.value })

        await f.scheduler.tick()
        XCTAssertEqual(f.driver.discoverCallCount, 1)

        f.scheduler.requestAXRefresh()
        await f.scheduler.tick()
        XCTAssertEqual(f.driver.discoverCallCount, 2)

        // A noisy Chromium/Electron accessibility tree can emit several related
        // notifications for one visual update. Do not restart the retry burst.
        f.scheduler.requestAXRefresh()
        await f.scheduler.tick()
        XCTAssertEqual(f.driver.discoverCallCount, 2)

        clock.value = clock.value.addingTimeInterval(0.21)
        await f.scheduler.tick()
        clock.value = clock.value.addingTimeInterval(0.21)
        await f.scheduler.tick()

        XCTAssertEqual(f.driver.discoverCallCount, 4)
        XCTAssertEqual(f.scheduler.lastAXWakeAt, Date(timeIntervalSince1970: 1_777_000_000))
    }

    func testAdaptiveGenerationCapacityMatchesQianniuMemoryPolicy() {
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let policy = AdaptiveConcurrencyPolicy(physicalMemoryBytes: 16 << 30)
        XCTAssertEqual(
            policy.limit(queueDepth: 20, availableMemoryBytes: 10 << 30, activeCleanup: 0, now: now),
            9
        )
        policy.recordBackpressure(now: now)
        XCTAssertEqual(
            policy.limit(queueDepth: 20, availableMemoryBytes: 10 << 30, activeCleanup: 0, now: now),
            4
        )
    }

    func testThreeConsecutiveDeliveriesForceDiscoveryBeforeFourth() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-send-fairness", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = AutoReplyPersistentState.empty
        for sequence in 1...4 {
            let uid = String(format: "GZC-%06d", sequence)
            let message = PDDChatMessage(
                id: "m\(sequence)", sender: .customer, content: "q\(sequence)",
                displayTime: "10:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_000)
            )
            let timeline = try AutoReplyTimeline.make(messages: [message])
            let batch = try XCTUnwrap(timeline.freeze(after: .empty))
            let capture = AutoReplyCapture(
                uid: uid, fullHistory: [message], batch: batch,
                customerCursor: timeline.cursor, unexpectedServiceMessageIDs: []
            )
            state.jobs.append(AutoReplyJob(
                id: UUID(), uid: uid, sequence: sequence, state: .ready,
                capture: capture, reply: "r\(sequence)", deliveryOutcome: nil,
                confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
                lastError: nil
            ))
        }
        state.nextSequence = 4
        let store = AutoReplyStore(rootDirectory: root)
        try store.save(state)
        let driver = ControlledAutoReplyDriver(capturesByUID: [:])
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: ControlledReplyGenerator(delayNanoseconds: 0),
            store: store,
            configuredMaximumConcurrentGenerations: 1,
            availableMemoryBytes: { 64 << 30 }
        )
        scheduler.start()

        for _ in 0..<8 where driver.sendCallCount < 3 { await scheduler.tick() }
        XCTAssertEqual(driver.sendCallCount, 3)
        XCTAssertGreaterThanOrEqual(driver.discoverCallCount, 1)
        for _ in 0..<6 where driver.sendCallCount < 4 { await scheduler.tick() }
        XCTAssertEqual(driver.sendCallCount, 4)
    }
}

@MainActor
private final class SchedulerFixture {
    let root: URL
    let driver: ControlledAutoReplyDriver
    let generator: ControlledReplyGenerator
    let scheduler: AutoReplyScheduler

    init(
        capturesByUID: [String: [[String]]],
        generationDelayNanoseconds: UInt64 = 1_000_000,
        uiOperationTimeout: Duration = .seconds(3),
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdd-scheduler-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        driver = ControlledAutoReplyDriver(capturesByUID: capturesByUID)
        generator = ControlledReplyGenerator(delayNanoseconds: generationDelayNanoseconds)
        scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: generator,
            store: AutoReplyStore(rootDirectory: root),
            configuredMaximumConcurrentGenerations: 4,
            availableMemoryBytes: { 64 << 30 },
            uiOperationTimeout: uiOperationTimeout,
            now: now
        )
        scheduler.start()
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func runTicks(_ count: Int) async {
        for _ in 0..<count {
            await scheduler.tick()
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    func runUntilCompletedJobs(_ count: Int) async {
        for _ in 0..<100 {
            await scheduler.tick()
            if scheduler.jobs.filter({ $0.state == .completed }).count >= count { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("100 ticks 内未完成 \(count) 个任务")
    }
}

private final class SchedulerTestClock: @unchecked Sendable {
    var value: Date
    init(_ value: Date) { self.value = value }
}

private func makeFrozenCapture(
    uid: String,
    ids: [String],
    after cursor: AutoReplyCursor
) throws -> AutoReplyCapture {
    let previous = (0..<cursor.count).map {
        PDDChatMessage(
            id: "previous-\($0)", sender: .customer, content: "previous-\($0)",
            displayTime: "09:00", kind: .text, capturedAt: Date(timeIntervalSince1970: 1)
        )
    }
    let messages = ids.map {
        PDDChatMessage(
            id: $0, sender: .customer, content: $0,
            displayTime: "10:00", kind: .text, capturedAt: Date(timeIntervalSince1970: 2)
        )
    }
    let history = previous + messages
    let timeline = try AutoReplyTimeline.make(messages: history)
    let start = previous.isEmpty ? .empty : try AutoReplyTimeline.make(messages: previous).cursor
    return AutoReplyCapture(
        uid: uid, fullHistory: history, batch: try timeline.freeze(after: start),
        customerCursor: timeline.cursor, unexpectedServiceMessageIDs: []
    )
}

private func videoAttachment(messageID: String, sha256: String? = nil) -> AutoReplyVideoAttachment {
    AutoReplyVideoAttachment(
        messageID: messageID,
        localURL: URL(fileURLWithPath: "/tmp/\(messageID).mp4"),
        sha256: sha256 ?? messageID,
        byteCount: 1,
        durationSeconds: 1,
        width: 1,
        height: 1,
        videoCodec: "H.264",
        audioCodec: nil,
        frames: [],
        transcript: nil,
        diagnostic: nil
    )
}

private func makeVideoCapture(
    uid: String,
    messageID: String
) throws -> AutoReplyCapture {
    let video = PDDChatMessage(
        id: messageID, sender: .customer, content: "[视频]",
        displayTime: "10:00", kind: .video, capturedAt: Date(timeIntervalSince1970: 2)
    )
    let history = [video]
    let timeline = try AutoReplyTimeline.make(messages: history)
    return AutoReplyCapture(
        uid: uid, fullHistory: history, batch: try timeline.freeze(after: .empty),
        customerCursor: timeline.cursor, unexpectedServiceMessageIDs: []
    )
}

@MainActor
final class ControlledAutoReplyDriver: AutoReplyAutomationDriver {
    var officialTransferAttempts: [PDDOfficialEscalation] = []
    var verifiedOfficialAttempts: [PDDOfficialEscalation] = []
    var officialTransferResult: PDDReplyThenTransferResult = .ambiguous("no notice yet")

    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        try lease.validate()
        officialTransferAttempts.append(escalation)
        let submission = try XCTUnwrap(replyThenTransferSubmission)
        try beforeSubmitting(submission)
        return officialTransferResult
    }

    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        try lease.validate()
        verifiedOfficialAttempts.append(escalation)
        return .ambiguous("no notice yet")
    }

    var timeoutDiscoveryCandidate: PDDDiscoveryTimeoutHandoff?
    private(set) var timeoutDiscoveryTransfers: [PDDDiscoveryTimeoutHandoff] = []
    var timeoutDiscoverySubmission: PDDReplyThenTransferAttempt?
    private(set) var timeoutVerificationAttempts: [PDDDiscoveryTimeoutHandoff] = []
    private(set) var releasedTimeoutTriggers: [PDDDiscoveryTimeoutHandoff] = []

    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff? { timeoutDiscoveryCandidate }

    func transferDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, excludedRecipients: Set<String>,
                                  lease: UIOperationLease, beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        try lease.validate()
        XCTAssertEqual(lease.uid, candidate.uid)
        timeoutDiscoveryTransfers.append(candidate)
        timeoutDiscoveryCandidate = nil
        if let submission = timeoutDiscoverySubmission {
            try beforeSubmitting(submission)
            return .ambiguous("no notice yet")
        }
        return .confirmed(agentLabel: "客服甲")
    }

    func verifyDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        try lease.validate()
        timeoutVerificationAttempts.append(candidate)
        return .ambiguous("no notice yet")
    }

    func finishDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff) throws {
        releasedTimeoutTriggers.append(candidate)
    }

    var verifiedCaptures: [String: AutoReplyCapture] = [:]
    private(set) var mediaCaptureIDs: [String] = []

    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date] {
        Dictionary(uniqueKeysWithValues: cursors.keys.filter { verifiedCaptures[$0] != nil }.map { ($0, .distantPast) })
    }

    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? {
        verifiedCaptures.removeValue(forKey: uid)
    }

    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture {
        try lease.validate()
        mediaCaptureIDs.append(messageID)
        var enriched = capture
        if capture.batch?.events.contains(where: { $0.messageID == messageID && $0.kind == .video }) == true {
            enriched.pendingVideoMessageIDs.append(messageID)
        } else {
            enriched.imageAttachments.append(.init(messageID: messageID,
                sourceURL: URL(string: "https://example.invalid/image.png")!,
                localURL: URL(fileURLWithPath: "/tmp/replay-image.png"),
                mimeType: "image/png", byteCount: 1, sha256: "replay"))
        }
        return enriched
    }

    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult {
        XCTAssertFalse(expectedCustomerMessageIDs.isEmpty)
        return try await transferToAnyHuman(uid: uid, lease: lease)
    }
    var supportsTextDeliveryTracking = false
    var reconciliationResults: [AutoReplyDeliveryResult] = []
    var reconciliationCalls = 0
    func reconcileTextDelivery(uid: String, text: String, deliveryID: UUID,
        expectedCustomerMessageIDs: Set<String>, lease: UIOperationLease) async throws -> AutoReplyDeliveryResult {
        try lease.validate()
        reconciliationCalls += 1
        return reconciliationResults.isEmpty ? .uncertain("waiting") : reconciliationResults.removeFirst()
    }
    var visibleLocators: [PDDConversationLocator]?
    func visibleConversationsSnapshot() -> [PDDConversationLocator]? { visibleLocators }
    var sentOutgoingImages: [[DatasetReplyImage]] = []
    var sentImageDeliveryIDs: [UUID] = []
    func send(uid: String, text: String, outgoingImages: [DatasetReplyImage], deliveryID: UUID,
              expectedCustomerCursor: AutoReplyCursor, expectedCustomerMessageIDs: Set<String>,
              lease: UIOperationLease) async throws -> AutoReplyDeliveryResult {
        try lease.validate()
        if !outgoingImages.isEmpty {
            sentOutgoingImages.append(outgoingImages)
            sentImageDeliveryIDs.append(deliveryID)
        }
        return try await send(uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor,
            expectedCustomerMessageIDs: expectedCustomerMessageIDs)
    }
    var captureOverridesByUID: [String: AutoReplyCapture] = [:]
    var discoveries: [AutoReplyDiscovery] = []
    var deliveryResults: [AutoReplyDeliveryResult] = []
    var sentExpectedCustomerMessageIDs: [Set<String>] = []
    var transferResults: [AutoReplyTransferResult] = []
    var transferPrecommitFailures = 0
    var replyThenTransferSubmission: PDDReplyThenTransferAttempt?
    var replyThenVerificationResults: [PDDReplyThenTransferResult] = []
    var recheckedTransferTargets: [Set<String>] = []
    var unexpectedServiceMessageIDsByUID: [String: [String]] = [:]
    var baselineCustomerCountByUID: [String: Int] = [:]
    var serviceMessageIDsByUID: [String: [String]] = [:]
    var serviceMessageContentsByID: [String: String] = [:]
    var ocrDiagnosticByUID: [String: String] = [:]
    var pendingVideoMessageIDsByUID: [String: [String]] = [:]
    var videoRecoveryTargets: [String] = []
    var preflightMessagesByUID: [String: [PDDChatMessage]] = [:]
    var preflightError: Error?
    var sendError: Error?
    var beforeSend: (() async -> Void)?
    var discoverError: Error?
    var discoverNeverReturns = false
    var cleanupNeverReturns = false
    func revokeCurrentUIOperation(operationID: UUID) async {
        if cleanupNeverReturns {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
    }
    var captureErrorsByUID: [String: Error] = [:]
    var preflightErrorsByUID: [String: Error] = [:]
    private(set) var latestLease: UIOperationLease?
    private var capturesByUID: [String: [[String]]]
    private(set) var sentTexts: [String] = []
    private(set) var sendCallCount = 0
    private(set) var transferredUIDs: [String] = []
    private(set) var discoverCallCount = 0
    private(set) var captureCallCount = 0
    private(set) var preflightCallCount = 0
    private(set) var captureCallCountByUID: [String: Int] = [:]
    private(set) var captureIncludeImages: [Bool] = []
    private(set) var maximumConcurrentUICalls = 0
    private var concurrentUICalls = 0

    init(capturesByUID: [String: [[String]]]) {
        self.capturesByUID = capturesByUID
    }

    func discover() async throws -> [AutoReplyDiscovery] {
        beginUI(); defer { endUI() }
        discoverCallCount += 1
        if let discoverError { throw discoverError }
        let result = discoveries
        discoveries = []
        return result
    }

    func discover(lease: UIOperationLease) async throws -> [AutoReplyDiscovery] {
        latestLease = lease
        if discoverNeverReturns {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
        try lease.validate()
        let result = try await discover()
        try lease.validate()
        return result
    }

    func capture(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture {
        beginUI(); defer { endUI() }
        captureCallCount += 1
        captureCallCountByUID[uid, default: 0] += 1
        if let error = captureErrorsByUID[uid] { throw error }
        if let capture = captureOverridesByUID[uid] { return capture }
        var queue = capturesByUID[uid] ?? []
        let ids = queue.isEmpty ? [] : queue.removeFirst()
        capturesByUID[uid] = queue
        return try makeCapture(uid: uid, ids: ids, after: cursor)
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        captureIncludeImages.append(includeImages)
        return try await capture(uid: uid, after: cursor)
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        onlyVideoMessageID: String?, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        if let onlyVideoMessageID { videoRecoveryTargets.append(onlyVideoMessageID) }
        return try await capture(
            uid: uid, after: cursor, includeImages: includeImages, lease: lease
        )
    }

    func preflight(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? {
        preflightCallCount += 1
        if let error = preflightErrorsByUID[uid] { throw error }
        if let preflightError { throw preflightError }
        guard let messages = preflightMessagesByUID[uid] else { return nil }
        let timeline = try AutoReplyTimeline.make(messages: messages)
        return AutoReplyCapture(
            uid: uid,
            fullHistory: messages,
            batch: try timeline.freeze(after: cursor),
            customerCursor: timeline.cursor,
            unexpectedServiceMessageIDs: []
        )
    }

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor
    ) async throws -> AutoReplyDeliveryResult {
        beginUI(); defer { endUI() }
        sendCallCount += 1
        await beforeSend?()
        if let sendError { throw sendError }
        sentTexts.append(text)
        return deliveryResults.isEmpty
            ? .sent(serviceMessageID: "service-\(sendCallCount)")
            : deliveryResults.removeFirst()
    }

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> AutoReplyDeliveryResult {
        sentExpectedCustomerMessageIDs.append(expectedCustomerMessageIDs)
        return try await send(
            uid: uid,
            text: text,
            expectedCustomerCursor: expectedCustomerCursor
        )
    }

    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult {
        try lease.validate()
        transferredUIDs.append(uid)
        if transferPrecommitFailures > 0 {
            transferPrecommitFailures -= 1
            throw PDDTransferPrecommitError(detail: "chat history not loaded; no controls invoked")
        }
        return transferResults.isEmpty
            ? .transferred(agentLabel: "任意客服")
            : transferResults.removeFirst()
    }

    private(set) var replyThenTransferReasons: [CodexTransferReason] = []
    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                  excludedRecipients: Set<String>, transferReason: CodexTransferReason, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        replyThenTransferReasons.append(transferReason)
        if let submission = replyThenTransferSubmission {
            XCTAssertEqual(expectedCustomerMessageIDs.count, 1)
            try beforeSubmitting(submission)
            transferredUIDs.append(uid)
            return .ambiguous("no notice yet")
        }
        switch try await transferToAnyHuman(uid: uid, lease: lease) {
        case .transferred(let label): return .confirmed(agentLabel: label)
        case .failed(let detail): return .failed(detail)
        }
    }

    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease
    ) async throws -> PDDReplyThenTransferResult {
        try lease.validate()
        recheckedTransferTargets.append(expectedCustomerMessageIDs)
        return replyThenVerificationResults.isEmpty ? .ambiguous("no notice yet") : replyThenVerificationResults.removeFirst()
    }

    private func makeCapture(uid: String, ids: [String], after cursor: AutoReplyCursor) throws -> AutoReplyCapture {
        if ids.isEmpty, let count = baselineCustomerCountByUID[uid] {
            return AutoReplyCapture(
                uid: uid,
                fullHistory: [],
                batch: nil,
                customerCursor: AutoReplyCursor(count: count, digest: String(repeating: "c", count: 64)),
                unexpectedServiceMessageIDs: unexpectedServiceMessageIDsByUID[uid] ?? []
            )
        }
        let messages = ids.map {
            PDDChatMessage(
                id: $0,
                sender: .customer,
                content: $0,
                displayTime: "10:00",
                kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_000)
            )
        }
        let previousMessages = (0..<cursor.count).map {
            PDDChatMessage(
                id: "previous-\($0)", sender: .customer, content: "previous-\($0)",
                displayTime: "09:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_776_000_000)
            )
        }
        let services = (serviceMessageIDsByUID[uid] ?? []).map {
            PDDChatMessage(
                id: $0, sender: .service, content: serviceMessageContentsByID[$0] ?? $0,
                displayTime: "10:00", kind: .text,
                capturedAt: Date(timeIntervalSince1970: 1_777_000_000)
            )
        }
        let fullHistory = previousMessages + messages + services
        let timeline = try AutoReplyTimeline.make(messages: fullHistory)
        let effectiveStart = cursor.count == 0 ? AutoReplyCursor.empty : try AutoReplyTimeline.make(messages: previousMessages).cursor
        return AutoReplyCapture(
            uid: uid,
            fullHistory: fullHistory,
            batch: try timeline.freeze(after: effectiveStart),
            customerCursor: timeline.cursor,
            unexpectedServiceMessageIDs: unexpectedServiceMessageIDsByUID[uid] ?? [],
            ocrDiagnostic: ocrDiagnosticByUID[uid],
            pendingVideoMessageIDs: pendingVideoMessageIDsByUID[uid] ?? []
        )
    }

    private func beginUI() {
        concurrentUICalls += 1
        maximumConcurrentUICalls = max(maximumConcurrentUICalls, concurrentUICalls)
    }

    private func endUI() { concurrentUICalls -= 1 }
}

private enum FixtureSchedulerError: LocalizedError {
    case discovery
    var errorDescription: String? { "fixture discovery failed" }
}

private struct FixedImageReplyGenerator: AutoReplyGenerating {
    let image: DatasetReplyImage
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        CodexReplyResult(reply: "Here is the card sample.", threadID: "image-thread", outgoingImages: [image])
    }
}

private final class ControlledReplyGenerator: AutoReplyGenerating, @unchecked Sendable {
    private let lock = NSLock()
    private let delayNanoseconds: UInt64
    private var currentCalls = 0
    private var storedMaximumConcurrentCalls = 0
    private var storedTargetIDs: [[String]] = []

    init(delayNanoseconds: UInt64) {
        self.delayNanoseconds = delayNanoseconds
    }

    var maximumConcurrentCalls: Int { locked { storedMaximumConcurrentCalls } }
    var targetIDs: [[String]] { locked { storedTargetIDs } }

    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        let ids = capture.batch?.events.map(\.messageID) ?? []
        locked {
            currentCalls += 1
            storedMaximumConcurrentCalls = max(storedMaximumConcurrentCalls, currentCalls)
            storedTargetIDs.append(ids)
        }
        try await Task.sleep(nanoseconds: delayNanoseconds)
        locked { currentCalls -= 1 }
        return CodexReplyResult(reply: "回复:" + ids.joined(separator: ","), threadID: "thread-\(capture.uid)")
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }
}

private struct SelectiveGenerationError: LocalizedError {
    var errorDescription: String? { "fixture generation failed" }
}

private actor SelectivelyFailingReplyGenerator: AutoReplyGenerating {
    let failingUID: String

    init(failingUID: String) { self.failingUID = failingUID }

    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        if capture.uid == failingUID { throw SelectiveGenerationError() }
        let ids = capture.batch?.events.map(\.messageID) ?? []
        return CodexReplyResult(
            reply: "回复:" + ids.joined(separator: ","),
            threadID: "thread-\(capture.uid)"
        )
    }
}

private struct TransferReplyGenerator: AutoReplyGenerating {
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        CodexReplyResult(
            reply: "好的，我帮您转人工处理～",
            threadID: "thread-\(capture.uid)",
            action: .replyThenTransfer,
            transferReason: .customerExplicitlyRequestedHuman
        )
    }
}

private struct TransferAwareReplyGenerator: AutoReplyGenerating {
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        let text = capture.batch?.events.map(\.messageID).joined(separator: ",") ?? ""
        if text.contains("我要人工客服") {
            return CodexReplyResult(
                reply: "好的，我帮您转人工处理～",
                threadID: "thread-\(capture.uid)",
                action: .replyThenTransfer,
                transferReason: .customerExplicitlyRequestedHuman
            )
        }
        return CodexReplyResult(reply: "回复:\(text)", threadID: "thread-\(capture.uid)")
    }
}

private actor AlwaysFailingCodexGenerator: AutoReplyGenerating {
    let error: Error
    private(set) var callCount = 0
    init(error: Error) { self.error = error }
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        callCount += 1
        throw error
    }
    func calls() -> Int { callCount }
}

private struct IsolationFaultGenerator: AutoReplyGenerating {
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        if capture.uid == "hung" {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
        return CodexReplyResult(reply: "healthy reply", threadID: "thread-\(capture.uid)")
    }
}

@MainActor
private final class CustomerAbsenceFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let locator: PDDConversationLocator
    let otherLocator = PDDConversationLocator(nickname: "here***")
    let uid: String
    let otherUID: String
    let clock = SchedulerTestClock(Date(timeIntervalSince1970: 100))
    let driver: ControlledAutoReplyDriver
    let generator = ControlledReplyGenerator(delayNanoseconds: 0)
    let store: AutoReplyStore
    let scheduler: AutoReplyScheduler

    init(messageID: String = "old-message", nickname: String = "gone***") throws {
        locator = PDDConversationLocator(nickname: nickname)
        uid = PDDConversationKey.make(locator: locator)
        otherUID = PDDConversationKey.make(locator: otherLocator)
        driver = ControlledAutoReplyDriver(capturesByUID: [uid: [[messageID, "new-message"]]])
        driver.visibleLocators = [otherLocator]
        store = AutoReplyStore(rootDirectory: root)
        var state = AutoReplyPersistentState.empty
        state.nextSequence = 2
        state.conversationLocatorsByUID = [uid: locator, otherUID: otherLocator]
        state.jobs = [AutoReplyJob(id: UUID(), uid: uid, sequence: 1, state: .ready,
            capture: try makeFrozenCapture(uid: uid, ids: [messageID], after: .empty),
            reply: "old generated reply", deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil),
            AutoReplyJob(id: UUID(), uid: otherUID, sequence: 2, state: .ready,
            capture: try makeFrozenCapture(uid: otherUID, ids: ["other-message"], after: .empty),
            reply: "healthy reply", deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
            retries: 0, nextAttemptAt: nil, lastError: nil)]
        try store.save(state)
        let testClock = clock
        scheduler = try AutoReplyScheduler(driver: driver, generator: generator, store: store,
            now: { testClock.value })
        scheduler.setDeliveryEnabled(false)
        scheduler.start()
    }

    func discover(at seconds: TimeInterval) async {
        clock.value = Date(timeIntervalSince1970: seconds)
        scheduler.requestAXRefresh()
        await scheduler.tick()
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private struct AbsenceHangingGenerator: AutoReplyGenerating {
    let uid: String
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        if capture.uid == uid {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
        return .init(reply: "healthy reply", threadID: "healthy")
    }
}

private func schedulingCapture(uid: String, ids: [String], after count: Int) throws -> AutoReplyCapture {
    let history = ids.map { PDDChatMessage(id: $0, sender: .customer, content: $0, displayTime: nil, kind: .text, capturedAt: Date(timeIntervalSince1970: 100)) }
    let timeline = try AutoReplyTimeline.make(messages: history)
    let prefix = try AutoReplyTimeline.make(messages: Array(history.prefix(count))).cursor
    return .init(uid: uid, fullHistory: history, batch: try timeline.freeze(after: prefix), customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [])
}

private final class SchedulingGenerator: AutoReplyGenerating, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AutoReplyCapture] = []
    var captures: [AutoReplyCapture] { lock.lock(); defer { lock.unlock() }; return stored }
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        record(capture)
        return .init(reply: "new answer", threadID: "test")
    }
    private func record(_ capture: AutoReplyCapture) { lock.lock(); defer { lock.unlock() }; stored.append(capture) }
}

private final class ActiveDeliveryOrderingGenerator:
    AutoReplyGenerating, AutoReplyGenerationPolicyProviding, @unchecked Sendable {
    let serializesGenerationBehindActiveDelivery = true
    private let lock = NSLock()
    private var stored: [AutoReplyCapture] = []

    var captures: [AutoReplyCapture] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        lock.lock()
        stored.append(capture)
        lock.unlock()
        let targetIDs = capture.batch?.customerMessageIDs.sorted() ?? []
        return CodexReplyResult(reply: "reply:" + targetIDs.joined(separator: ","), threadID: "test")
    }
}

private final class DeliveryRecorderSpy: PinduoduoV2DeliveryRecording, @unchecked Sendable {
    struct VerifiedSend: Equatable {
        let receipt: PinduoduoV2GenerationReceipt
        let text: String
        let serviceMessageID: String
        let occurredAt: Date
    }

    private let lock = NSLock()
    private var storedVerifiedSends: [VerifiedSend] = []

    var verifiedSends: [VerifiedSend] {
        lock.lock()
        defer { lock.unlock() }
        return storedVerifiedSends
    }

    func enqueueVerifiedSend(receipt: PinduoduoV2GenerationReceipt, actualSentText: String,
                             serviceMessageID: String, occurredAt: Date) throws {
        lock.lock()
        storedVerifiedSends.append(.init(
            receipt: receipt, text: actualSentText,
            serviceMessageID: serviceMessageID, occurredAt: occurredAt
        ))
        lock.unlock()
    }

    func enqueueUnknown(receipt: PinduoduoV2GenerationReceipt, occurredAt: Date) throws {}
    func flushPending() async {}
}
