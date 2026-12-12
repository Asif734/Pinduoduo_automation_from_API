import ApplicationServices
import AppKit
import CoreGraphics
import Foundation

enum PDDPermissionSettingsPage: Equatable {
    case accessibility
    case screenRecording

    fileprivate var url: URL {
        switch self {
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        }
    }
}

enum AutoReplyScope: Equatable {
    case testUID(String)
    case allUsersLocked
    case allUsers
}

enum AutoReplyRuntimeCreationError: LocalizedError {
    case codexUnavailable
    case knowledgeResourcesUnavailable
    case senseVoiceResourcesUnavailable
    case codexPrewarmFailed
    case pinduoduoV2Unavailable

    var errorDescription: String? {
        switch self {
        case .codexUnavailable: return BilingualText.lines("未找到可执行的本机 Codex CLI", "No executable local Codex CLI was found")
        case .knowledgeResourcesUnavailable: return BilingualText.lines("主要知识目录或检索运行资源不可用", "Primary knowledge folder or retrieval runtime is unavailable")
        case .senseVoiceResourcesUnavailable: return BilingualText.lines("未找到完整的 SenseVoiceSmall INT8 资源", "Complete SenseVoiceSmall INT8 resources were not found")
        case .codexPrewarmFailed: return BilingualText.lines("Codex CLI 启动检查未通过", "Codex CLI startup check failed")
        case .pinduoduoV2Unavailable: return BilingualText.lines("拼多多 V2 API 未就绪", "Pinduoduo V2 API is not ready")
        }
    }
}

@MainActor
protocol AutoReplyRunning: AnyObject {
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws
    var onStateChange: (@MainActor () -> Void)? { get set }
    var jobs: [AutoReplyJob] { get }
    var currentUIOwner: String? { get }
    var latestCapture: AutoReplyCapture? { get }
    var liveGenerationCount: Int { get }
    var lastAXWakeAt: Date? { get }
    var codexExecutablePath: String? { get }
    var latestKnowledgeDiagnostic: KnowledgeRetrievalDiagnostic? { get }
    var latestResourceSnapshot: RuntimeResourceSnapshot? { get }
    var lastRuntimeIssue: String? { get }
    var latestVideoStatus: PDDVideoProgressStatus? { get }
    var officialEscalationNeedsReview: Bool { get }
    var captureTimeoutNeedsReview: Bool { get }
    func setDeliveryEnabled(_ enabled: Bool)
    func canDeleteJob(_ id: UUID) -> Bool
    func deleteJob(_ id: UUID) throws
    func requestAXRefresh()
    func start()
    func stop()
    func tick() async
}

extension AutoReplyScheduler: AutoReplyRunning {}

extension AutoReplyRunning {
    func canDeleteJob(_ id: UUID) -> Bool { false }
    func deleteJob(_ id: UUID) throws { throw AutoReplyJobDeletionError.unavailable }
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws {}
    var latestVideoStatus: PDDVideoProgressStatus? { nil }
    var officialEscalationNeedsReview: Bool { false }
    var captureTimeoutNeedsReview: Bool { false }
}

@MainActor
final class AutoReplyViewModel: ObservableObject {
    @Published private(set) var isRunning = false
    @Published var isDryRun = false
    @Published private(set) var scope: AutoReplyScope = .allUsers
    @Published private(set) var status = BilingualText.lines("准备自动启动 · 截图红点 · OCR 正文 · AX 操作 · 10 秒兜底", "Preparing automatic startup · screenshot red dots · OCR text · AX actions · 10-second fallback")
    @Published private(set) var jobs: [AutoReplyJob] = []
    @Published private(set) var currentUIOwner: String?
    @Published private(set) var latestCapture: AutoReplyCapture?
    @Published private(set) var liveGenerationCount = 0
    @Published private(set) var lastAXWakeAt: Date?
    @Published private(set) var codexExecutablePath: String?
    @Published private(set) var latestKnowledgeDiagnostic: KnowledgeRetrievalDiagnostic?
    @Published private(set) var latestResourceSnapshot: RuntimeResourceSnapshot?
    @Published private(set) var lastRuntimeIssue: String?
    @Published private(set) var latestVideoStatus: PDDVideoProgressStatus?
    @Published private(set) var officialEscalationNeedsReview = false
    @Published private(set) var captureTimeoutNeedsReview = false
    @Published private(set) var compatibilityReport: PDDCompatibilityReport?
    @Published private(set) var logActionMessage: String?
    @Published private(set) var isManagingLogs = false
    @Published private(set) var isResettingData = false
    @Published private(set) var videoCaptureLaunchMessage: String?
    @Published private(set) var isLaunchingVideoCapture = false

    var canStart: Bool {
        !isResettingData && !(runtime is UnavailableAutoReplyRuntime) && compatibilityReport?.overallStatus != .fail
    }
    var canStop: Bool { desiredRunning || isRunning }
    var needsHostedAPIKey: Bool { (try? PinduoduoV2EnvironmentCredentialProvider().apiKey()) == nil }

    @Published private(set) var selectedServer = PinduoduoV2Server.selected

    var canChangeServer: Bool { !canStop && !isResettingData && prewarmTask == nil }

    func changeServer(_ server: PinduoduoV2Server) {
        guard canChangeServer, server != selectedServer else { return }
        UserDefaults.standard.set(server.rawValue, forKey: PinduoduoV2Server.preferenceKey)
        selectedServer = server
        compatibilityReport = nil
        startupPrepared = false
    }

    func saveHostedAPIKey(_ key: String) throws {
        try PinduoduoV2EnvironmentCredentialProvider.saveAPIKey(key)
        compatibilityReport = nil
        startupPrepared = false
        status = BilingualText.lines("托管 API 密钥已保存。准备好后请点击开始。",
                                     "Hosted API key saved. Press Start when ready.")
    }

    func canDeleteJob(_ id: UUID) -> Bool { runtime.canDeleteJob(id) }

    func deleteJob(_ id: UUID) {
        let number = jobs.first(where: { $0.id == id })?.sequence
        do {
            try runtime.deleteJob(id)
            refreshSnapshot()
            status = BilingualText.lines("已删除任务 #\(number ?? 0)，聊天记录已保留", "Deleted task #\(number ?? 0); chat history preserved")
        } catch {
            refreshSnapshot()
            status = BilingualText.lines("删除失败：\(error.localizedDescription)", "Delete failed: \(error.localizedDescription)")
        }
    }

    private let runtime: any AutoReplyRunning
    private let identity: PDDRuntimeIdentity
    private let sessionLock: any AutoReplyLocking
    private let permissionCheck: @Sendable () -> Bool
    private let screenRecordingPermissionCheck: @Sendable () -> Bool
    private let permissionSettingsOpener: (PDDPermissionSettingsPage) -> Bool
    private let permissionPrompt: @Sendable () -> Bool
    private let axNotificationListener: any AXNotificationListening
    private let runIntentStore: any AutoReplyRunIntentStoring
    private let diskHealthChecker: (any AutoReplyDiskHealthChecking)?
    private let compatibilityCheck: @MainActor () async -> PDDCompatibilityReport
    private let startupPrewarm: (@Sendable () async throws -> Void)?
    private let relaunchForReset: @MainActor () throws -> Void
    private var loopTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var startupPrepared = false
    private var handledInitialAppearance = false
    @Published private(set) var desiredRunning = false

    init(
        runtime: any AutoReplyRunning,
        identity: PDDRuntimeIdentity = .currentAutoReply(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
        ),
        sessionLock: any AutoReplyLocking = AutoReplySessionLock(),
        permissionCheck: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
        screenRecordingPermissionCheck: @escaping @Sendable () -> Bool = {
            CGPreflightScreenCaptureAccess()
        },
        permissionSettingsOpener: @escaping (PDDPermissionSettingsPage) -> Bool = {
            NSWorkspace.shared.open($0.url)
        },
        axNotificationListener: (any AXNotificationListening)? = nil,
        runIntentStore: any AutoReplyRunIntentStoring = VolatileAutoReplyRunIntentStore(),
        diskHealthChecker: (any AutoReplyDiskHealthChecking)? = nil,
        startupPrewarm: (@Sendable () async throws -> Void)? = nil,
        compatibilityCheck: @escaping @MainActor () async -> PDDCompatibilityReport = {
            await PDDCompatibilityChecker.check(apiProbe: LivePinduoduoV2ReadinessProbe(
                client: PinduoduoV2APIClient(server: PinduoduoV2Server.selected)))
        },
        relaunchForReset: @escaping @MainActor () throws -> Void = { try AutoReplyDataReset.relaunch() },
        permissionPrompt: @escaping @Sendable () -> Bool = {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
    ) {
        self.runtime = runtime
        self.identity = identity
        self.sessionLock = sessionLock
        self.permissionCheck = permissionCheck
        self.screenRecordingPermissionCheck = screenRecordingPermissionCheck
        self.permissionSettingsOpener = permissionSettingsOpener
        self.permissionPrompt = permissionPrompt
        self.runIntentStore = runIntentStore
        self.diskHealthChecker = diskHealthChecker
        self.startupPrewarm = startupPrewarm
        self.relaunchForReset = relaunchForReset
        self.compatibilityCheck = compatibilityCheck
        self.axNotificationListener = axNotificationListener ?? AXNotificationWakeup(logRoot: identity.dataRoot)
        self.runtime.onStateChange = { [weak self] in self?.refreshSnapshot() }
        self.axNotificationListener.callback = { [weak runtime] in
            runtime?.requestAXRefresh()
        }
        refreshSnapshot()
    }

    convenience init() {
        let mode = PDDAppMode(bundleIdentifier: Bundle.main.bundleIdentifier)
        let identity = PDDRuntimeIdentity.forMode(mode)
        let lock = AutoReplySessionLock(lockURLs: identity.sessionLockURLs)
        do {
            if try AutoReplyDataReset(root: identity.dataRoot).applyIfRequested(lock: lock) {
                URLCache.shared.removeAllCachedResponses()
                UserDefaults.standard.removePersistentDomain(forName: identity.bundleIdentifier)
            }
            let assembly = try Self.makeLiveRuntime(identity: identity)
            self.init(
                runtime: assembly.runtime,
                identity: identity,
                sessionLock: lock,
                runIntentStore: AutoReplyRunIntentStore(rootDirectory: identity.dataRoot),
                diskHealthChecker: AutoReplyDiskHealthChecker(rootDirectory: identity.dataRoot),
                startupPrewarm: { try await assembly.prewarmer.prepare() }
            )
        } catch {
            let unavailable = UnavailableAutoReplyRuntime()
            self.init(runtime: unavailable, identity: identity, sessionLock: lock)
            status = BilingualText.lines("初始化失败：\(error.localizedDescription)", "Initialization failed: \(error.localizedDescription)")
        }
    }

    func checkUnreadOnly() async {
        guard !isRunning else { return }
        status = BilingualText.lines("正在只读检查会话红点，不生成或发送回复…", "Checking unread markers only; no reply will be generated or sent…")
        do {
            let backend = LivePDDAXBackend()
            let detector = PDDLiveUnreadEvidenceDetector(requireConversationRows: true)
            let tree = try backend.readSemanticTree()
            // Repair only independently proven aliases in the already open
            // thread. The read-only check still never opens, generates or sends.
            try runtime.reconcileVisibleIdentity(in: tree)
            let unread = try await detector.unreadRows(in: tree)
            refreshSnapshot()
            if unread.isEmpty {
                status = BilingualText.lines("会话列表已读取，未匹配到客户未读红点。未发送消息。", "Conversation list read successfully; no customer unread marker matched. No message sent.")
            } else {
                let names = unread.map(\.visibleLabel).joined(separator: ", ")
                status = BilingualText.lines("检测到 \(unread.count) 个未读会话：\(names)。仅检查，未打开客户或发送消息。", "Detected \(unread.count) unread conversation(s): \(names). Check only; no customer opened or message sent.")
            }
        } catch {
            status = BilingualText.lines("未读检查失败：\(error.localizedDescription)", "Unread check failed: \(error.localizedDescription)")
        }
    }

    func viewAppeared() {
        guard !handledInitialAppearance, !(runtime is UnavailableAutoReplyRuntime) else { return }
        handledInitialAppearance = true
        desiredRunning = false
        do {
            try runIntentStore.save(desiredRunning: false)
            status = BilingualText.lines("已停止 · 请手动开始", "Stopped · press Start when ready")
        } catch {
            status = BilingualText.lines(
                "已停止 · 无法重置上次运行状态：\(error.localizedDescription)",
                "Stopped · could not reset the previous run state: \(error.localizedDescription)"
            )
        }
    }

    func viewDisappeared() {
        // SwiftUI may transiently remove the main view while AppKit presents the
        // independent progress panel. Autonomous reply must continue until the
        // user explicitly presses Stop or the process exits.
    }

    func start() {
        guard !isRunning, !isResettingData else { return }
        guard canStart else {
            status = BilingualText.lines("兼容性检查未通过；请修复失败项后重新检查", "Compatibility check failed; fix the failed items and check again")
            return
        }
        desiredRunning = true
        do {
            try runIntentStore.save(desiredRunning: true)
        } catch {
            status = BilingualText.lines("等待运行环境恢复：\(error.localizedDescription)", "Waiting for the runtime environment to recover: \(error.localizedDescription)")
            scheduleEnvironmentRecovery()
            return
        }
        beginStartupPreparation()
    }

    private func beginStartupPreparation() {
        guard desiredRunning, !isRunning, prewarmTask == nil else { return }
        guard !startupPrepared, let startupPrewarm else {
            attemptRuntimeStart()
            return
        }
        status = BilingualText.lines("正在预热 OCR、SenseVoice 并检查托管 API…", "Prewarming OCR and SenseVoice and checking the hosted API…")
        prewarmTask = Task { [weak self] in
            do {
                try await startupPrewarm()
                guard let self, !Task.isCancelled, self.desiredRunning else { return }
                self.startupPrepared = true
                self.prewarmTask = nil
                self.attemptRuntimeStart()
            } catch {
                guard let self, !Task.isCancelled, self.desiredRunning else { return }
                self.prewarmTask = nil
                self.status = BilingualText.lines("启动预热失败，等待自动重试：\(error.localizedDescription)", "Startup prewarm failed; waiting to retry automatically: \(error.localizedDescription)")
                self.scheduleEnvironmentRecovery()
            }
        }
    }

    private func attemptRuntimeStart() {
        guard desiredRunning, !isRunning else { return }
        do {
            try diskHealthChecker?.check()
        } catch {
            status = BilingualText.lines("等待运行环境恢复：\(error.localizedDescription)", "Waiting for the runtime environment to recover: \(error.localizedDescription)")
            scheduleEnvironmentRecovery()
            return
        }
        guard permissionCheck() || permissionPrompt() else {
            status = BilingualText.lines("需要辅助功能权限；请在系统设置中允许本应用", "Accessibility permission is required; allow this app in System Settings")
            scheduleEnvironmentRecovery()
            return
        }
        guard screenRecordingPermissionCheck() else {
            status = BilingualText.lines("需要录屏权限；等待系统设置授权后自动继续", "Screen Recording permission is required; operation will continue after authorization")
            scheduleEnvironmentRecovery()
            return
        }
        do {
            guard try sessionLock.acquire() else {
                status = BilingualText.lines("另一个自动回复实例正在运行", "Another automatic-reply instance is running")
                scheduleEnvironmentRecovery()
                return
            }
        } catch {
            status = BilingualText.lines("运行锁失败：\(error.localizedDescription)", "Runtime lock failed: \(error.localizedDescription)")
            scheduleEnvironmentRecovery()
            return
        }

        runtime.setDeliveryEnabled(!isDryRun)
        runtime.start()
        axNotificationListener.start()
        isRunning = true
        recoveryTask?.cancel()
        recoveryTask = nil
        status = isDryRun
            ? BilingualText.lines("运行中 · 干运行（不会发送）", "Running · dry run (nothing will be sent)")
            : BilingualText.lines("运行中 · 允许 AX 发送", "Running · AX sending enabled")
        loopTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.isRunning {
                await self.runtime.tick()
                self.refreshSnapshot()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func scheduleEnvironmentRecovery() {
        guard desiredRunning, recoveryTask == nil else { return }
        recoveryTask = Task { [weak self] in
            var delay: UInt64 = 1
            while let self, !Task.isCancelled, self.desiredRunning, !self.isRunning {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled else { return }
                self.beginStartupPreparation()
                delay = min(30, delay * 2)
            }
            self?.recoveryTask = nil
        }
    }

    func stop() {
        stop(releasingSessionLock: true)
    }

    private func stop(releasingSessionLock: Bool) {
        desiredRunning = false
        recoveryTask?.cancel()
        recoveryTask = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        status = BilingualText.lines("已停止", "Stopped")
        do {
            try runIntentStore.save(desiredRunning: false)
        } catch {
            status = BilingualText.lines("停止意图保存失败：\(error.localizedDescription)", "Could not save the stop intent: \(error.localizedDescription)")
        }
        guard isRunning else { return }
        isRunning = false
        loopTask?.cancel()
        loopTask = nil
        runtime.stop()
        axNotificationListener.stop()
        if releasingSessionLock { sessionLock.release() }
        refreshSnapshot()
    }

    func resetAutomationData() {
        guard !isResettingData, !isManagingLogs else { return }
        let reset = AutoReplyDataReset(root: identity.dataRoot)
        isResettingData = true
        do {
            guard try sessionLock.acquire() else { throw AutoReplyDataReset.ResetError.anotherInstanceRunning }
            stop(releasingSessionLock: false)
            try reset.request()
            status = BilingualText.lines("正在重置自动化数据并重新启动…", "Resetting automation data and reopening…")
            do {
                try relaunchForReset()
            } catch {
                try reset.cancelRequest()
                throw error
            }
        } catch {
            sessionLock.release()
            isResettingData = false
            status = BilingualText.lines("重置失败：\(error.localizedDescription)", "Reset failed: \(error.localizedDescription)")
        }
    }

    func setDryRun(_ enabled: Bool) {
        guard !isRunning else { return }
        isDryRun = enabled
    }

    func openRecordsDirectory() {
        let directory = identity.dataRoot
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    func launchVideoCapture(
        using launcher: URL? = Bundle.main.url(forResource: "launch_pdd_video_capture", withExtension: "sh")
    ) async {
        guard !isLaunchingVideoCapture else { return }
        guard let launcher else {
            videoCaptureLaunchMessage = BilingualText.lines(
                "找不到视频捕获启动脚本。请重新安装自动化应用。",
                "Video capture launcher is missing. Reinstall the automation app."
            )
            return
        }
        isLaunchingVideoCapture = true
        videoCaptureLaunchMessage = nil
        defer { isLaunchingVideoCapture = false }

        do {
            let result = try await Task.detached(priority: .utility) {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = [launcher.path]
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (status: process.terminationStatus, detail: String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            }.value
            if result.status == 0 {
                videoCaptureLaunchMessage = BilingualText.lines(
                    "拼多多商家版正在启动，已请求启用视频捕获。",
                    "Merchant is opening with video capture enabled."
                )
            } else {
                let detail = result.detail.isEmpty ? "Exit status \(result.status)" : result.detail
                videoCaptureLaunchMessage = BilingualText.lines("无法启动视频捕获。", "Could not start video capture.")
                    + "\n" + detail
            }
        } catch {
            videoCaptureLaunchMessage = BilingualText.lines("无法运行视频捕获脚本。", "Could not run the video capture launcher.")
                + "\n" + error.localizedDescription
        }
    }

    func openRequiredPermissionSettings() {
        if !permissionCheck() {
            _ = permissionSettingsOpener(.accessibility)
            status = BilingualText.lines("已打开辅助功能权限设置", "Accessibility permission settings opened")
        } else if !screenRecordingPermissionCheck() {
            _ = permissionSettingsOpener(.screenRecording)
            status = BilingualText.lines("已打开录屏与系统录音权限设置", "Screen and system-audio recording settings opened")
        } else {
            status = BilingualText.lines("所需权限已开启", "Required permissions are enabled")
        }
    }

    func runCompatibilityCheck() async {
        status = BilingualText.lines("正在检查兼容性…", "Checking compatibility…")
        let server = selectedServer
        let report = await compatibilityCheck()
        guard server == selectedServer else { return }
        compatibilityReport = report
        status = report.summary
    }

    func exportCompatibilityReport(to destination: URL) throws {
        guard let compatibilityReport else {
            throw CocoaError(.fileNoSuchFile)
        }
        try compatibilityReport.redactedJSON().write(to: destination, options: .atomic)
    }

    func saveCompatibilityReport() {
        guard compatibilityReport != nil else {
            status = BilingualText.lines("请先运行兼容性检查", "Run the compatibility check first")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "拼多多兼容性检查-\(Int(Date().timeIntervalSince1970)).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try exportCompatibilityReport(to: url)
            status = BilingualText.lines("兼容性报告已导出", "Compatibility report exported")
        } catch {
            status = BilingualText.lines("兼容性报告导出失败：\(error.localizedDescription)", "Compatibility report export failed: \(error.localizedDescription)")
        }
    }

    func downloadLogs() async {
        guard !isManagingLogs, !isResettingData else { return }
        isManagingLogs = true
        defer { isManagingLogs = false }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Pinduoduo-Logs-\(formatter.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        logActionMessage = BilingualText.lines("正在打包日志…", "Compressing logs…")
        let root = identity.dataRoot
        do {
            try await Task.detached(priority: .utility) {
                try AutomationStepLog.exportArchive(root: root, to: destination)
            }.value
            logActionMessage = BilingualText.lines("日志已保存：\(destination.lastPathComponent)",
                                                   "Logs saved as \(destination.lastPathComponent)")
        } catch AutomationStepLog.ArchiveError.noLogs {
            logActionMessage = BilingualText.lines("没有可下载的日志", "No logs to download")
        } catch {
            logActionMessage = BilingualText.lines("下载日志失败：\(error.localizedDescription)",
                                                   "Could not download logs. \(error.localizedDescription)")
        }
    }

    func deleteLogs() async {
        guard !isManagingLogs, !isResettingData else { return }
        isManagingLogs = true
        defer { isManagingLogs = false }

        let root = identity.dataRoot
        do {
            let deleted = try await Task.detached(priority: .utility) {
                try AutomationStepLog.deleteLogs(root: root)
            }.value
            logActionMessage = deleted
                ? BilingualText.lines("日志已删除", "Logs deleted")
                : BilingualText.lines("没有可删除的日志", "No logs to delete")
        } catch {
            logActionMessage = BilingualText.lines("删除日志失败：\(error.localizedDescription)",
                                                   "Could not delete logs. \(error.localizedDescription)")
        }
    }

    private func refreshSnapshot() {
        jobs = runtime.jobs
        currentUIOwner = runtime.currentUIOwner
        latestCapture = runtime.latestCapture
        liveGenerationCount = runtime.liveGenerationCount
        lastAXWakeAt = runtime.lastAXWakeAt
        codexExecutablePath = runtime.codexExecutablePath
        latestKnowledgeDiagnostic = runtime.latestKnowledgeDiagnostic
        latestResourceSnapshot = runtime.latestResourceSnapshot
        lastRuntimeIssue = runtime.lastRuntimeIssue
        latestVideoStatus = runtime.latestVideoStatus
        officialEscalationNeedsReview = runtime.officialEscalationNeedsReview
        captureTimeoutNeedsReview = runtime.captureTimeoutNeedsReview
    }

    private struct LiveRuntimeAssembly: Sendable {
        let runtime: AutoReplyScheduler
        let prewarmer: PDDStartupPrewarmer
    }

    private static func makeLiveRuntime(identity: PDDRuntimeIdentity) throws -> LiveRuntimeAssembly {
        let root = identity.dataRoot
        let leaseGate = PDDUIOperationLeaseGate()
        let videoRelay = PDDVideoTransferRelay()
        let videoRegistry = PDDVideoTransferRegistry()
        let videoRoot = root.appendingPathComponent("videos", isDirectory: true)
        let videoAnalysisInbox = PDDVideoAnalysisInbox(
            stateURL: videoRoot.appendingPathComponent("content-hashes.json"),
            legacySchedulerRoot: root
        )
        let videoStateStore = PDDDurableVideoTransferStore(
            url: videoRoot.appendingPathComponent("transfer-state.json")
        )
        let backend = LeaseValidatedPDDAXBackend(
            base: LivePDDAXBackend(), gate: leaseGate
        )
        let senseVoice = PDDSenseVoiceResourceLocator.resolve().flatMap { resources in
            PythonRuntimeResolver.resolve(resourceRootURL: Bundle.main.resourceURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")).map { python in
                PDDSenseVoiceFactory.make(resources: resources, pythonURL: python.executableURL,
                    knowledgeSitePackagesURL: python.executableURL.deletingLastPathComponent())
            }
        }
        let speechTranscriber: any PDDVideoSpeechTranscribing
        if let senseVoice {
            speechTranscriber = PDDAppleThenFallbackVideoSpeechTranscriber(
                primary: PDDAppleVideoSpeechTranscriber(), fallback: senseVoice
            )
        } else {
            // Native speech can return no transcript; video frames remain usable.
            speechTranscriber = PDDAppleVideoSpeechTranscriber()
        }
        let videoArmer = PDDVideoTransferArmer(
            destinationRoot: videoRoot,
            registry: videoRegistry,
            analysisInbox: videoAnalysisInbox,
            stateStore: videoStateStore,
            speechTranscriber: speechTranscriber,
            eventHandler: { event in
                await videoRelay.send(event)
                if event.phase == .readyForGeneration {
                    try? await videoStateStore.transition(key: event.key, to: .admitted)
                }
            }
        )
        let ocrEngine = PDDPaddleOCREngine()
        let conversation = PDDAXConversationDriver(
            backend: backend,
            chatStore: PerUserChatStore(rootDirectory: root),
            allowedUIDs: nil,
            ocrSupplement: PDDLiveOCRSupplement(engine: ocrEngine),
            imageResolver: PDDAXImagePreviewResolver(
                clicker: CGEventPDDImageDoubleClicker(),
                reader: LivePDDImagePreviewReader()
            ),
            imageDownloader: PDDCustomerImageDownloader(),
            imageRootDirectory: root.appendingPathComponent("images", isDirectory: true),
            videoArmer: videoArmer,
            videoPreviewOpener: PDDAXVideoPreviewOpener(backend: backend, logRoot: root)
        )
        let sender = PDDAXReplySender(backend: backend, opener: conversation, logRoot: root,
            observeSnapshot: { uid, snapshot, targetIDs in
                try conversation.observeSendSnapshot(uid: uid, root: snapshot, expectedCustomerMessageIDs: targetIDs)
            })
        let transferer = PDDAXConversationTransferer(
            backend: backend, opener: conversation, clicker: CGEventPDDTransferClicker(), logRoot: root
        )
        let driver = PDDLiveAutoReplyDriver(
            conversationDriver: conversation, sender: sender,
            transferer: transferer, leaseGate: leaseGate
        )
        let credentials = PinduoduoV2EnvironmentCredentialProvider()
        let apiClient = PinduoduoV2APIClient()
        let deliveryRecorder = PinduoduoV2DeliveryRecorder(
            rootDirectory: root, client: apiClient, credentials: credentials
        )
        let scheduler = try AutoReplyScheduler(
            driver: driver,
            generator: PinduoduoV2ReplyGenerator(
                rootDirectory: root, client: apiClient, credentials: credentials,
                currentServer: { PinduoduoV2Server.selected }
            ),
            hostedDeliveryRecorder: deliveryRecorder,
            store: AutoReplyStore(rootDirectory: root),
            codexExecutablePath: PinduoduoV2Server.selected.baseURL.absoluteString,
            generationTimeout: .seconds(660)
        )
        try CustomerMessageReceipts(root: root).prepare()
        AutomationStepLog.record(root: root, uid: nil, step: "runtime-created",
            detail: "version=\(AppBuildInfo.versionLabel); generation=pinduoduo-v2-hosted; store=pinduoduo-default; incoming-transfer=contextual-reply; outgoing-transfer=rotation; message-receipts=enabled")
        let sink = AutoReplyVideoSchedulerSink(scheduler: scheduler)
        Task {
            await videoRelay.install { event in
                await sink.receive(event)
            }
        }
        scheduler.setBackgroundLifecycleHandler { revision, enabled in
            guard await videoRegistry.setDesired(revision: revision, enabled: enabled),
                  enabled else { return }
            let batches = await MainActor.run { sink.pendingBatches() }
            for batch in batches {
                let completed = Set(batch.completedAttachmentsByMessageID.keys)
                    .union(batch.failedMessageIDs)
                    .union(batch.duplicateMessageIDs)
                for messageID in batch.expectedMessageIDs where !completed.contains(messageID) {
                    guard await videoRegistry.isEnabled(for: revision) else { return }
                    let key = PDDVideoTransferKey(uid: batch.uid, messageID: messageID)
                    if let record = try? await videoStateStore.record(key) {
                        if record.phase == .waitingForRetry { continue }
                        if record.phase == .terminalFailure {
                            await videoRelay.send(.init(uid: batch.uid, messageID: messageID,
                                phase: .failed, diagnostic: "Video retries already exhausted; ask product problem"))
                            continue
                        }
                    }
                    switch PDDBackgroundVideoRecovery.action(
                        root: videoRoot, uid: batch.uid, messageID: messageID
                    ) {
                    case .reopen(let uid, let messageID):
                        await MainActor.run { sink.requestRecovery(uid: uid, messageID: messageID) }
                    case .prepareEvidence(let uid, let messageID, let stableURL):
                        _ = await videoRegistry.start(key: key) {
                            await PDDBackgroundVideoRecovery.resumeStableVideo(
                                root: videoRoot, uid: uid, messageID: messageID,
                                stableURL: stableURL,
                                analysisInbox: videoAnalysisInbox,
                                speechTranscriber: speechTranscriber,
                                failureHandler: { error in
                                    await videoArmer.reportFailure(uid: uid, messageID: messageID, error: error)
                                },
                                eventHandler: { event in await videoRelay.send(event) }
                            )
                        }
                    }
                }
            }
            while await videoRegistry.isEnabled(for: revision) {
                if let due = try? await videoStateStore.claimDueRecords() {
                    for record in due {
                        guard await videoRegistry.isEnabled(for: revision) else { return }
                        let stillPending = await MainActor.run {
                            sink.pendingBatches().contains {
                                $0.uid == record.uid && $0.expectedMessageIDs.contains(record.messageID)
                            }
                        }
                        guard stillPending else {
                            // A question already sent for this video must not
                            // reopen the answered turn or resend that question.
                            try? await videoStateStore.transition(key: record.key,
                                to: .terminalFailure, failure: record.failure,
                                failureDetail: record.failureDetail)
                            continue
                        }
                        let stableURL = PDDBackgroundVideoRecovery.stableVideoURL(
                            root: videoRoot, key: record.key
                        )
                        if FileManager.default.fileExists(atPath: stableURL.path) {
                            _ = await videoRegistry.start(key: record.key) {
                                await PDDBackgroundVideoRecovery.resumeStableVideo(
                                    root: videoRoot, uid: record.uid,
                                    messageID: record.messageID, stableURL: stableURL,
                                    analysisInbox: videoAnalysisInbox,
                                    speechTranscriber: speechTranscriber, recovered: true,
                                    failureHandler: { error in
                                        try? FileManager.default.removeItem(at: stableURL)
                                        await videoArmer.reportFailure(uid: record.uid,
                                            messageID: record.messageID, error: error)
                                    },
                                    eventHandler: { event in
                                        await videoRelay.send(event)
                                        if event.phase == .readyForGeneration {
                                            try? await videoStateStore.transition(
                                                key: event.key, to: .admitted
                                            )
                                        }
                                    }
                                )
                            }
                        } else {
                            await MainActor.run {
                                sink.requestRecovery(uid: record.uid, messageID: record.messageID)
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let prewarmer = PDDStartupPrewarmer(
            warmOCR: { try await ocrEngine.prewarm() },
            warmKnowledge: {},
            warmSenseVoice: { if let senseVoice { try await senseVoice.prepare() } },
            checkCodex: {
                let key = try credentials.apiKey()
                _ = try await apiClient.routed(to: PinduoduoV2Server.selected).status(apiKey: key, cacheLifetime: 0)
                await deliveryRecorder.flushPending()
            }
        )
        return LiveRuntimeAssembly(runtime: scheduler, prewarmer: prewarmer)
    }
}

@MainActor
private final class AutoReplyVideoSchedulerSink {
    weak var scheduler: AutoReplyScheduler?
    init(scheduler: AutoReplyScheduler) { self.scheduler = scheduler }
    func receive(_ event: PDDVideoTransferEvent) async {
        await scheduler?.receiveVideoTransferEvent(event)
    }
    func pendingBatches() -> [PDDPendingVideoBatch] {
        scheduler?.pendingVideoBatchesSnapshot ?? []
    }
    func requestRecovery(uid: String, messageID: String) {
        scheduler?.requestVideoRecovery(uid: uid, messageID: messageID)
    }
}

@MainActor
private final class UnavailableAutoReplyRuntime: AutoReplyRunning {
    var onStateChange: (@MainActor () -> Void)?
    var jobs: [AutoReplyJob] { [] }
    var currentUIOwner: String? { nil }
    var latestCapture: AutoReplyCapture? { nil }
    var liveGenerationCount: Int { 0 }
    var lastAXWakeAt: Date? { nil }
    var codexExecutablePath: String? { nil }
    var latestKnowledgeDiagnostic: KnowledgeRetrievalDiagnostic? { nil }
    var latestResourceSnapshot: RuntimeResourceSnapshot? { nil }
    var lastRuntimeIssue: String? { nil }
    var latestVideoStatus: PDDVideoProgressStatus? { nil }
    func setDeliveryEnabled(_ enabled: Bool) {}
    func start() {}
    func stop() {}
    func tick() async {}
    func requestAXRefresh() {}
}
