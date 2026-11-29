import AppKit
import Foundation

struct AutoReplyDataReset {
    enum ResetError: LocalizedError {
        case anotherInstanceRunning

        var errorDescription: String? {
            BilingualText.lines("另一个自动回复实例正在运行，请先退出该实例。", "Quit the other automation instance before resetting.")
        }
    }

    let root: URL
    private var requestURL: URL {
        root.deletingLastPathComponent().appendingPathComponent(".\(root.lastPathComponent)-reset-request")
    }

    var isRequested: Bool { FileManager.default.fileExists(atPath: requestURL.path) }

    func request() throws {
        try FileManager.default.createDirectory(at: requestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: requestURL, options: .atomic)
    }

    func cancelRequest() throws {
        if isRequested { try FileManager.default.removeItem(at: requestURL) }
    }

    func applyIfRequested(lock: any AutoReplyLocking) throws -> Bool {
        guard isRequested else { return false }
        guard try lock.acquire() else { throw ResetError.anotherInstanceRunning }
        defer { lock.release() }
        guard isRequested else { return false }

        let files = FileManager.default
        if files.fileExists(atPath: root.path) { try files.removeItem(at: root) }
        try cancelRequest()
        return true
    }

    @MainActor
    static func relaunch() throws {
        // Wait for the old process to exit before the fresh runtime touches the data root.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", """
            n=0
            while /bin/kill -0 "$1" 2>/dev/null; do
                [ "$n" -lt 150 ] || exit 1
                /bin/sleep 0.1
                n=$((n + 1))
            done
            exec /usr/bin/open "$2"
            """, "relaunch-automation", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        NSApplication.shared.terminate(nil)
    }
}
