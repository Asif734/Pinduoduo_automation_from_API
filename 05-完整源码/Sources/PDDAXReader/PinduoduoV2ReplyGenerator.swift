import CryptoKit
import Foundation

struct PinduoduoV2ReplyGenerator: DurableJobAutoReplyGenerating, AutoReplyGenerationPolicyProviding, Sendable {
    let rootDirectory: URL
    let client: PinduoduoV2APIClient
    let credentials: any PinduoduoV2CredentialProviding
    let now: @Sendable () -> Date
    let sleep: @Sendable (Duration) async throws -> Void
    let overallWait: TimeInterval
    let currentServer: @Sendable () -> PinduoduoV2Server

    var serializesGenerationBehindActiveDelivery: Bool { true }

    init(
        rootDirectory: URL,
        client: PinduoduoV2APIClient = PinduoduoV2APIClient(),
        credentials: any PinduoduoV2CredentialProviding = PinduoduoV2EnvironmentCredentialProvider(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        overallWait: TimeInterval = 600,
        currentServer: (@Sendable () -> PinduoduoV2Server)? = nil
    ) {
        self.rootDirectory = rootDirectory
        self.client = client
        self.credentials = credentials
        self.now = now
        self.sleep = sleep
        self.overallWait = overallWait
        self.currentServer = currentServer ?? { client.server }
    }

    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult {
        throw PinduoduoV2ClientError.invalidRequest("Hosted generation requires the durable local job ID")
    }

    func generate(jobID: UUID, capture: AutoReplyCapture) async throws -> CodexReplyResult {
        let store = PinduoduoV2GenerationOutboxStore(rootDirectory: rootDirectory)
        var record = try PinduoduoV2RequestBuilder(rootDirectory: rootDirectory, now: now, server: currentServer())
            .freeze(localJobID: jobID, capture: capture)
        guard record.phase != .expired else { throw PinduoduoV2ClientError.expired }
        let mediaBindingCode = PinduoduoV2GenerationOutboxRecord.invalidMediaBindingCode
        if record.hostedJobID == nil, record.lastErrorCode == mediaBindingCode || record.hasInvalidMediaBindings {
            record.markInvalidMediaBindings()
            try store.save(record)
            throw PinduoduoV2ClientError.invalidRequest("\(mediaBindingCode): frozen media request requires review")
        }
        if record.phase == .failed {
            throw PinduoduoV2ClientError.jobFailed(
                code: record.lastErrorCode ?? "CODEX_FAILED", message: record.lastErrorMessage)
        }
        let key = try credentials.apiKey()
        guard let server = record.boundServer else {
            throw PinduoduoV2ClientError.invalidRequest("The original hosted server could not be verified. Review this job before retrying.")
        }
        let client = client.routed(to: server)
        if record.server == nil {
            record.server = server
            try store.save(record)
        }
        let deadline = now().addingTimeInterval(overallWait)

        if record.hostedJobID == nil {
            try validateFrozenFiles(record.files)
            _ = try await retryRequest(record: record, operationName: "status", deadline: deadline) {
                try await client.status(apiKey: key, now: now())
            }
            do {
                let frozen = record
                let accepted = try await retryRequest(record: frozen, operationName: "submit", deadline: deadline) {
                    try await client.submit(frozen, apiKey: key)
                }
                record.hostedJobID = accepted.jobId
                record.pollURL = accepted.pollUrl
                record.phase = accepted.status == "recovery_required" ? .recoveryRequired : .accepted
                try store.save(record)
                // A replay may return an original terminal failure caused
                // by conflicting input. Preserve its binding and poll the
                // error; rejected input cannot replace synchronized hashes.
                if accepted.status != "failed" && accepted.status != "expired" {
                    try PinduoduoV2HistoryLedger(rootDirectory: rootDirectory, customerUID: record.customerUid, server: server)
                        .markAccepted(messages: record.messageFingerprints, media: record.mediaFingerprints)
                }
            } catch let error as PinduoduoV2ClientError {
                if case .http(400, let code, _, _, _) = error, code == mediaBindingCode {
                    record.markInvalidMediaBindings()
                    try store.save(record)
                } else if case .http(let status, let code, let message, _, _) = error,
                          [400, 409, 413, 415].contains(status) {
                    record.phase = .failed
                    record.lastErrorCode = code ?? "HTTP_\(status)"
                    record.lastErrorMessage = message
                    try store.save(record)
                } else if error.retryable {
                    // An interrupted POST may already have been accepted. The
                    // only permitted recovery is replay of these frozen bytes
                    // and the existing idempotency key.
                    record.phase = .recoveryRequired
                    try store.save(record)
                    throw PinduoduoV2ClientError.recoveryPending
                } else if case .invalidJSON = error {
                    record.phase = .recoveryRequired
                    try store.save(record)
                    throw PinduoduoV2ClientError.recoveryPending
                }
                throw error
            }
        }

        guard let hostedJobID = record.hostedJobID,
              let pollString = record.pollURL,
              let pollURL = URL(string: pollString) else {
            throw PinduoduoV2ClientError.invalidResponse("Accepted outbox is missing its hosted job binding")
        }
        while true {
            try Task.checkCancellation()
            guard now() < deadline else {
                record.phase = .recoveryRequired
                try store.save(record)
                throw PinduoduoV2ClientError.overallDeadline
            }
            do {
                let job = try await retryRequest(record: record, operationName: "poll", deadline: deadline) {
                    try await client.poll(url: pollURL, expectedJobID: hostedJobID,
                        customerUID: record.customerUid, historyVersion: record.historyVersion, apiKey: key)
                }
                switch job.status {
                case "queued", "processing":
                    if record.phase == .recoveryRequired { throw PinduoduoV2ClientError.recoveryPending }
                    try await sleep(.milliseconds(Int.random(in: 1_500...3_000)))
                case "recovery_required":
                    record.phase = .recoveryRequired
                    try store.save(record)
                    AutomationStepLog.record(root: rootDirectory, uid: record.customerUid,
                        step: "hosted-recovery-required", detail: operationDetail(record, operationName: "poll"))
                    throw PinduoduoV2ClientError.recoveryPending
                case "completed":
                    guard let binding = job.binding,
                          let digest = job.resultDigest,
                          let reply = job.reply,
                          let action = CodexReplyAction(rawValue: reply.action),
                          let transferReason = CodexTransferReason(rawValue: reply.transferReason) else {
                        throw PinduoduoV2ClientError.invalidResponse("Completed job omitted validated output")
                    }
                    let receipt = PinduoduoV2GenerationReceipt(
                        jobId: binding.jobId,
                        platform: binding.platform,
                        storeId: binding.storeId,
                        customerUid: binding.customerUid,
                        historyVersion: binding.historyVersion,
                        resultDigest: digest, server: server
                    )
                    record.phase = .completed
                    record.result = receipt
                    try store.save(record)
                    return CodexReplyResult(
                        reply: reply.replyText,
                        threadID: hostedJobID,
                        action: action,
                        transferReason: transferReason,
                        hostedGeneration: receipt
                    )
                case "failed":
                    let code = job.error?.code ?? "CODEX_FAILED"
                    record.phase = .failed
                    record.lastErrorCode = code
                    record.lastErrorMessage = job.error?.message
                    try store.save(record)
                    throw PinduoduoV2ClientError.jobFailed(code: code, message: job.error?.message)
                case "expired":
                    throw PinduoduoV2ClientError.expired
                default:
                    throw PinduoduoV2ClientError.invalidResponse("Unknown Pinduoduo V2 job state: \(job.status)")
                }
            } catch PinduoduoV2ClientError.expired {
                // Both a terminal JSON reply and HTTP 410 expire the same job.
                record.phase = .expired
                try store.save(record)
                throw PinduoduoV2ClientError.expired
            } catch let error as PinduoduoV2ClientError where error.retryable {
                record.phase = .recoveryRequired
                try store.save(record)
                throw PinduoduoV2ClientError.recoveryPending
            }
        }
    }

    private func retryRequest<Value>(
        record: PinduoduoV2GenerationOutboxRecord,
        operationName: String,
        deadline: Date,
        operation: () async throws -> Value
    ) async throws -> Value {
        var retries = 0
        var decodeRetries = 0
        let detail = operationDetail(record, operationName: operationName)
        while true {
            try Task.checkCancellation()
            guard now() < deadline else { throw PinduoduoV2ClientError.overallDeadline }
            do { return try await operation() }
            catch let error as PinduoduoV2ClientError {
                if case .http(let status, _, _, _, let requestID) = error {
                    AutomationStepLog.record(root: rootDirectory, uid: record.customerUid, step: "hosted-http-error",
                        detail: "\(detail); http_status=\(status); request_id=\(requestID ?? "-"); attempt=\(retries + 1)")
                } else if case .transport = error {
                    AutomationStepLog.record(root: rootDirectory, uid: record.customerUid, step: "hosted-transport-error",
                        detail: "\(detail); attempt=\(retries + 1)")
                }

                if case .invalidJSON = error, decodeRetries < 2 {
                    decodeRetries += 1
                    AutomationStepLog.record(root: rootDirectory, uid: record.customerUid, step: "hosted-response-decode-retry",
                        detail: "\(detail); \(error.localizedDescription)")
                } else if !error.retryable {
                    throw error
                }
                guard retries < 3, now() < deadline else { throw error }
                retries += 1
                let seconds = min(30.0, pow(2.0, Double(retries - 1)))
                let jitter = Double.random(in: 0...(seconds * 0.25))
                let delay = max(seconds + jitter, error.retryAfter ?? 0)
                guard delay < deadline.timeIntervalSince(now()) else { throw PinduoduoV2ClientError.overallDeadline }
                try await sleep(.milliseconds(Int(delay * 1_000)))
            }
        }
    }

    private func operationDetail(_ record: PinduoduoV2GenerationOutboxRecord, operationName: String) -> String {
        "job=\(record.localJobID); server=\(record.boundServer?.rawValue ?? "-"); operation=\(operationName); hosted_job=\(record.hostedJobID ?? "-")"
    }

    private func validateFrozenFiles(_ files: [PinduoduoV2FrozenFile]) throws {
        for file in files {
            let url = URL(fileURLWithPath: file.path)
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == file.byteCount, digest == file.sha256 else {
                throw PinduoduoV2ClientError.invalidRequest("Frozen media changed for \(file.mediaID)")
            }
        }
    }
}
