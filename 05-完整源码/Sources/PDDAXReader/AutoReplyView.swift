import SwiftUI

struct AutoReplyView: View {
    @StateObject private var model: AutoReplyViewModel
    @StateObject private var progressPanel: AutoReplyProgressPanelController
    @StateObject private var mediaPermissions: PDDMediaPermissionController
    @State private var confirmingLogDeletion = false
    @State private var confirmingDataReset = false
    @State private var showingHostedKeySetup = false
    @State private var checkedHostedKeyOnLaunch = false
    @AppStorage(PDDTransferExclusions.defaultsKey) private var transferExclusions = ""
    @State private var showingTransferExclusions = false
    @State private var transferExclusionsDraft = ""

    @MainActor
    init() {
        let model = AutoReplyViewModel()
        let permissions = PDDMediaPermissionController()
        _model = StateObject(wrappedValue: model)
        _progressPanel = StateObject(wrappedValue: AutoReplyProgressPanelController(model: model, mediaPermissions: permissions))
        _mediaPermissions = StateObject(wrappedValue: permissions)
    }

    @MainActor
    init(model: AutoReplyViewModel) {
        let permissions = PDDMediaPermissionController()
        _model = StateObject(wrappedValue: model)
        _progressPanel = StateObject(wrappedValue: AutoReplyProgressPanelController(model: model, mediaPermissions: permissions))
        _mediaPermissions = StateObject(wrappedValue: permissions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(AppBuildInfo.displayName) \(AppBuildInfo.versionLabel)")
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)

            HStack(spacing: 10) {
                Button {
                    model.canStop ? model.stop() : model.start()
                } label: {
                    toolbarLabel(model.canStop ? "停止" : "开始", model.canStop ? "Stop" : "Start")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStop && (!model.canStart || mediaPermissions.isRequesting))

                Button { Task { await mediaPermissions.requestPermissions() } } label: {
                    toolbarLabel("文件权限", "File permission")
                }
                .disabled(model.canStop || mediaPermissions.isRequesting)
                .help(BilingualText.lines("开始前请求下载文件夹与视频语音识别权限", "Request Downloads and video speech-recognition access before Start"))

                Button { progressPanel.toggleCollapsed() } label: {
                    toolbarLabel("收起／展开进度浮窗", "Collapse / expand progress")
                }

                Button { model.openRecordsDirectory() } label: {
                    toolbarLabel("打开本地记录", "Open local records")
                }

                Button { model.openRequiredPermissionSettings() } label: {
                    toolbarLabel("打开权限设置", "Open permission settings")
                }

                Toggle(BilingualText.lines("干运行（不发送）", "Dry run (do not send)"), isOn: Binding(
                    get: { model.isDryRun },
                    set: { model.setDryRun($0) }
                ))
                .disabled(model.isRunning)
                .fixedSize()

                Spacer(minLength: 0)
            }

            if let permissionStatus = mediaPermissions.statusText {
                HStack(spacing: 10) {
                    Text(permissionStatus).font(.caption).foregroundStyle(.secondary)
                    if !mediaPermissions.isRequesting {
                        if let status = mediaPermissions.fileStatus, status != .authorized {
                            Button { mediaPermissions.openSettings(.filesAndFolders) } label: {
                                toolbarLabel("打开文件权限设置", "Open file settings")
                            }
                        }
                        if let status = mediaPermissions.speechStatus, status != .authorized {
                            Button { mediaPermissions.openSettings(.speechRecognition) } label: {
                                toolbarLabel("打开语音权限设置", "Open speech settings")
                            }
                        }
                    }
                }
            }

                Text(BilingualText.lines(
                    "范围：红点或新消息触发 · AX 读取 · 托管 API 生成 · 发送后复查",
                    "Scope: unread or new-message trigger · AX capture · hosted API generation · post-send checks"
                ))
                    .foregroundStyle(.secondary)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

            Text(model.status)
                .font(.headline)
            Text(BilingualText.lines(
                "当前 UI owner：\(model.currentUIOwner ?? "空闲")",
                "Current UI owner: \(model.currentUIOwner ?? "Idle")"
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let video = model.latestVideoStatus {
                let stage = BilingualText.split(AutoReplyProgressPresentation.videoStageName(video.phase))
                Text(BilingualText.lines(
                    "最近视频记录：\(video.messageID) · \(stage.chinese)",
                    "Latest video: \(video.messageID) · \(stage.english)"
                ))
                    .font(.caption.monospaced())
                    .foregroundStyle(.blue)
            }
            if model.officialEscalationNeedsReview {
                Text(BilingualText.lines("平台客服协助转接待核对", "Official support transfer needs review"))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if model.captureTimeoutNeedsReview {
                Text(BilingualText.lines("捕获超时转接待核对", "Capture timeout transfer needs review"))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            GroupBox(BilingualText.lines("运行环境与健康状态", "Environment and health")) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Button {
                            Task { await model.runCompatibilityCheck() }
                        } label: {
                            toolbarLabel("兼容性检查", "Compatibility check")
                        }
                        if model.compatibilityReport != nil {
                            Button { model.saveCompatibilityReport() } label: {
                                toolbarLabel("导出脱敏报告", "Export redacted report")
                            }
                        }
                        Button { Task { await model.checkUnreadOnly() } } label: {
                            toolbarLabel("只检查未读", "Check unread only")
                        }
                        .disabled(model.isRunning)
                        Button { showingHostedKeySetup = true } label: {
                            toolbarLabel("托管 API 密钥", "Hosted API Key")
                        }
                        .disabled(model.canStop)
                        .accessibilityIdentifier("hosted-api-key")
                        Menu(model.selectedServer.label) {
                            ForEach(PinduoduoV2Server.allCases, id: \.self) { server in
                                Button {
                                    model.changeServer(server)
                                } label: {
                                    if server == model.selectedServer {
                                        Label(server.label, systemImage: "checkmark")
                                    } else {
                                        Text(server.label)
                                    }
                                }
                            }
                        }
                        .disabled(!model.canChangeServer)
                        .accessibilityIdentifier("hosted-server")
                        Button {
                            transferExclusionsDraft = transferExclusions
                            showingTransferExclusions = true
                        } label: {
                            toolbarLabel("转移排除名单", "Transfer Exclusions")
                        }
                        .accessibilityIdentifier("transfer-exclusions")
                        Button { Task { await model.downloadLogs() } } label: {
                            toolbarLabel("下载日志", "Download Logs")
                        }
                        .disabled(model.isManagingLogs || model.isResettingData)
                        .accessibilityIdentifier("download-logs")
                        Button(role: .destructive) { confirmingLogDeletion = true } label: {
                            toolbarLabel("删除日志", "Delete Logs")
                        }
                        .disabled(model.isManagingLogs || model.isResettingData)
                        .accessibilityIdentifier("delete-logs")
                        Button(role: .destructive) { confirmingDataReset = true } label: {
                            toolbarLabel("重置自动化数据", "Reset Automation Data")
                        }
                        .disabled(model.isManagingLogs || model.isResettingData)
                        .accessibilityIdentifier("reset-automation-data")
                        .alert(BilingualText.lines("重置自动化数据？", "Reset automation data?"), isPresented: $confirmingDataReset) {
                            Button(BilingualText.lines("永久重置", "Reset Permanently"), role: .destructive) {
                                model.resetAutomationData()
                            }
                            Button(BilingualText.lines("取消", "Cancel"), role: .cancel) {}
                        } message: {
                            Text(BilingualText.lines(
                                "这将停止自动回复，永久清除本机的任务、聊天记录、附件、日志和转接轮换状态。应用将重新打开并等待手动开始。",
                                "This stops automation and permanently deletes its local jobs, chat history, attachments, logs, and transfer rotation. The app will reopen at Start."
                            ))
                        }
                    }
                    HStack(spacing: 10) {
                        Button { Task { await model.launchVideoCapture() } } label: {
                            if model.isLaunchingVideoCapture {
                                toolbarLabel("正在启动视频捕获…", "Starting video capture…")
                            } else {
                                toolbarLabel("启动视频捕获", "Start Video Capture")
                            }
                        }
                        .disabled(model.isLaunchingVideoCapture || model.isResettingData)
                        .accessibilityIdentifier("start-video-capture")
                        .help(BilingualText.lines(
                            "先退出拼多多商家版，然后点击此按钮重新打开并启用视频捕获。",
                            "Quit Pinduoduo Merchant first, then click to reopen it with video capture enabled."
                        ))
                        if let message = model.videoCaptureLaunchMessage {
                            Text(message).font(.caption)
                        }
                    }
                    if let message = model.logActionMessage {
                        Text(message)
                    }
                    if let report = model.compatibilityReport {
                        Text(report.summary)
                            .foregroundStyle(report.overallStatus == .fail ? .red : .orange)
                        ForEach(Array(report.items.enumerated()), id: \.offset) { _, item in
                            let detail = BilingualText.split(item.detail)
                            Text(BilingualText.lines(
                                "\(item.status.chineseLabel) · \(item.kind.chineseLabel)：\(detail.chinese)",
                                "\(item.status.englishLabel) · \(item.kind.englishLabel): \(detail.english)"
                            ))
                        }
                    }
                    Text(BilingualText.lines("托管 API：\(model.selectedServer.baseURL.absoluteString)", "Hosted API: \(model.selectedServer.baseURL.absoluteString)"))
                    Text(BilingualText.lines("范围：pinduoduo-default · 服务端管理客户历史与生成会话", "Scope: pinduoduo-default · server-managed customer history and generation sessions"))
                    if let diagnostic = model.latestKnowledgeDiagnostic {
                        let summary = BilingualText.split(AutoReplyProgressPresentation.knowledgeSummary(diagnostic))
                        Text(BilingualText.lines("知识：\(summary.chinese)", "Knowledge: \(summary.english)"))
                        if let sha = diagnostic.knowledgeBaseSHA256 {
                            Text(BilingualText.lines("知识库 SHA-256：\(sha)", "Knowledge-base SHA-256: \(sha)"))
                        }
                    } else {
                        Text(BilingualText.lines("知识：由托管服务器的已批准拼多多知识库提供", "Knowledge: supplied by the hosted server's approved Pinduoduo library"))
                    }
                    if let snapshot = model.latestResourceSnapshot {
                        let memory = ByteCountFormatter.string(fromByteCount: Int64(clamping: snapshot.availableMemoryBytes), countStyle: .memory)
                        Text(BilingualText.lines("资源：可用内存 \(memory) · 队列 \(snapshot.queueDepth) · 生成任务 \(snapshot.activeCLI)", "Resources: available memory \(memory) · queue \(snapshot.queueDepth) · generation tasks \(snapshot.activeCLI)"))
                    }
                    if let issue = model.lastRuntimeIssue {
                        Text(BilingualText.lines("最近警告（会继续运行）：\(issue)", "Latest warning (operation continues): \(issue)")).foregroundStyle(.orange)
                    }
                }
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox(BilingualText.lines("最近一次 AX／尾部 OCR 解析", "Latest AX / tail-OCR parse")) {
                if let capture = model.latestCapture {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(BilingualText.lines("用户：\(capture.uid) · 消息 \(capture.fullHistory.count) 条 · 客户游标 \(capture.customerCursor.count)", "User: \(capture.uid) · messages \(capture.fullHistory.count) · customer cursor \(capture.customerCursor.count)"))
                            .font(.caption.monospaced())
                        if let diagnostic = capture.ocrDiagnostic {
                            Text(BilingualText.lines("诊断：\(diagnostic)", "Diagnostic: \(diagnostic)"))
                                .font(.caption.monospaced())
                                .foregroundStyle(diagnostic.contains("失败") || diagnostic.contains("需要") ? .orange : .secondary)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(capture.fullHistory.suffix(30)), id: \.id) { message in
                                    let chineseSender = message.sender == .customer ? "客户" : "客服"
                                    let englishSender = message.sender == .customer ? "Customer" : "Service"
                                    let time = message.displayTime.map { "[\($0)] " } ?? ""
                                    let source = AutoReplyProgressPresentation.messageSourceLabel(message)
                                    let splitSource = BilingualText.split(source)
                                    Text(BilingualText.lines(
                                        "[\(splitSource.chinese)] \(time)\(chineseSender)：\(message.content)",
                                        "[\(splitSource.english)] \(time)\(englishSender): \(message.content)"
                                    ))
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(minHeight: 150, maxHeight: 260)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(BilingualText.lines("等待新消息；发送后会复查会话并核对提交记录…", "Waiting for new messages; conversations and submission receipts are rechecked after sending…"))
                        .foregroundStyle(.secondary)
                }
            }

            List(model.jobs) { job in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(job.uid).font(.headline)
                        Text(AutoReplyProgressPresentation.jobStageName(job, jobs: model.jobs)).font(.caption).foregroundStyle(
                            job.state == .uncertain || job.deliveryOutcome == .uncertain ? .orange : .secondary
                        )
                        Spacer()
                        AutoReplyJobDeleteButton(model: model, job: job)
                        Text("#\(job.sequence)").font(.caption.monospacedDigit())
                    }
                    Text(BilingualText.lines("客户游标：\(job.capture.customerCursor.count) · \(job.capture.customerCursor.digest.prefix(12))", "Customer cursor: \(job.capture.customerCursor.count) · \(job.capture.customerCursor.digest.prefix(12))"))
                        .font(.caption.monospaced())
                    if let reply = job.reply { Text(reply).lineLimit(3) }
                    if let error = job.lastError {
                        Text(job.omittedAt == nil
                            ? BilingualText.lines("错误：\(error)", "Error: \(error)")
                            : BilingualText.lines("原因：\(error)", "Reason: \(error)"))
                            .foregroundStyle(job.omittedAt == nil ? .red : .secondary).font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(16)
        .frame(minWidth: 1_100, minHeight: 720)
        .sheet(isPresented: $showingHostedKeySetup) {
            HostedAPIKeySetupView(save: model.saveHostedAPIKey)
        }
        .sheet(isPresented: $showingTransferExclusions) {
            transferExclusionsSheet
        }
        .alert(BilingualText.lines("删除日志？", "Delete logs?"), isPresented: $confirmingLogDeletion) {
            Button(BilingualText.lines("删除日志", "Delete Logs"), role: .destructive) {
                Task { await model.deleteLogs() }
            }
            Button(BilingualText.lines("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(BilingualText.lines(
                "这将永久删除本机已保存的诊断日志。后续操作会生成新日志。",
                "This permanently deletes saved diagnostic logs from this Mac. New activity will create new logs."
            ))
        }
        .onAppear {
            model.viewAppeared()
            if !checkedHostedKeyOnLaunch {
                checkedHostedKeyOnLaunch = true
                showingHostedKeySetup = model.needsHostedAPIKey
            }
            progressPanel.show()
            progressPanel.updateInteraction()
        }
        .onChange(of: model.isRunning) { _, _ in progressPanel.updateInteraction() }
        .onDisappear {
            model.viewDisappeared()
        }
    }

    private var transferExclusionsSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(BilingualText.lines("转移排除名单", "Transfer Exclusions"))
                .font(.headline)
            Text(BilingualText.lines(
                "每行填写一个客服账号，名称须与拼多多转移会话窗口一致。",
                "Enter one account per line using the name shown in Pinduoduo’s transfer dialog."
            ))
            TextEditor(text: $transferExclusionsDraft)
                .frame(minHeight: 120)
                .padding(4)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(.secondary.opacity(0.35))
                        .allowsHitTesting(false)
                }
                .accessibilityLabel(BilingualText.lines("排除的客服账号", "Excluded accounts"))
            HStack {
                Spacer()
                Button(BilingualText.lines("取消", "Cancel")) {
                    showingTransferExclusions = false
                }
                .keyboardShortcut(.cancelAction)
                Button(BilingualText.lines("保存", "Save")) {
                    transferExclusions = PDDTransferExclusions.names(from: transferExclusionsDraft)
                        .sorted()
                        .joined(separator: "\n")
                    showingTransferExclusions = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func toolbarLabel(_ chinese: String, _ english: String) -> some View {
        VStack(spacing: 2) {
            Text(chinese)
            Text(english).font(.caption)
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.vertical, 3)
    }
}
