import AVFoundation
import CryptoKit
import Foundation

struct PDDDownloadedCustomerVideo: Codable, Equatable, Sendable {
    let uid: String
    let messageID: String
    let key: PDDVideoTransferKey
    let fileURL: URL
    let summary: PDDVideoFileSummary
}

struct PDDCustomerVideoFrameManifest: Codable, Equatable, Sendable {
    let timestampSeconds: Double
    let fileName: String
    let sha256: String
}

struct PDDVideoTranscriptSegment: Codable, Equatable, Sendable {
    let startSeconds: Double
    let durationSeconds: Double
    let text: String
}

struct PDDCustomerVideoEvidenceManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let messageHash: String
    let durationSeconds: Double
    let width: Int
    let height: Int
    let frames: [PDDCustomerVideoFrameManifest]
    let audioFileName: String?
    let transcript: [PDDVideoTranscriptSegment]
    let transcriptText: String?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, messageHash, durationSeconds, width, height
        case frames, audioFileName, transcript, transcriptText
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(messageHash, forKey: .messageHash)
        try container.encode(durationSeconds, forKey: .durationSeconds)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(frames, forKey: .frames)
        try container.encodeIfPresent(audioFileName, forKey: .audioFileName)
        try container.encode(transcript, forKey: .transcript)
        try container.encode(transcriptText, forKey: .transcriptText)
    }
}

protocol PDDVideoSpeechTranscribing: Sendable {
    func transcribe(_ mediaURL: URL) async -> [PDDVideoTranscriptSegment]
}

struct PDDNoVideoSpeechTranscriber: PDDVideoSpeechTranscribing {
    func transcribe(_ mediaURL: URL) async -> [PDDVideoTranscriptSegment] { [] }
}

protocol PDDCustomerVideoEvidencePreparing: Sendable {
    func prepare(download: PDDDownloadedCustomerVideo) async throws -> AutoReplyVideoAttachment
}

private struct PDDCustomerVideoAudioExporter: Sendable {
    func export(from asset: AVURLAsset, to outputURL: URL) async throws -> Bool {
        guard let exporter = AVAssetExportSession(
            asset: asset, presetName: AVAssetExportPresetAppleM4A
        ) else { return false }
        if #available(macOS 15.0, *) {
            try await exporter.export(to: outputURL, as: .m4a)
        } else {
            exporter.outputURL = outputURL
            exporter.outputFileType = .m4a
            await exporter.export()
            guard exporter.status == .completed else {
                throw exporter.error ?? PDDCustomerVideoError.invalidMedia
            }
        }
        return FileManager.default.fileExists(atPath: outputURL.path)
    }
}

struct PDDCustomerVideoEvidencePreparer: PDDCustomerVideoEvidencePreparing {
    private struct CachedEvidence: Codable {
        let version: Int
        let uid: String
        let attachment: AutoReplyVideoAttachment
    }

    let rootURL: URL
    let transcriber: any PDDVideoSpeechTranscribing
    let frameExtractor: any PDDVideoFrameExtracting

    init(
        rootURL: URL,
        transcriber: any PDDVideoSpeechTranscribing = PDDNoVideoSpeechTranscriber(),
        frameExtractor: any PDDVideoFrameExtracting = PDDVideoFrameExtractor(maximumFrames: 20)
    ) {
        self.rootURL = rootURL
        self.transcriber = transcriber
        self.frameExtractor = frameExtractor
    }

    static func transcriptionInputURL(
        stagingURL: URL,
        audioFileName: String?,
        fallbackVideoURL: URL
    ) -> URL {
        guard let audioFileName else { return fallbackVideoURL }
        return stagingURL.appendingPathComponent(audioFileName)
    }

    func prepare(download: PDDDownloadedCustomerVideo) async throws -> AutoReplyVideoAttachment {
        try Task.checkCancellation()
        if let reused = reusableEvidence(for: download) { return reused }
        let staging = rootURL.appendingPathComponent(
            ".\(download.key.messageHash).\(UUID().uuidString)", isDirectory: true
        )
        let final = rootURL.appendingPathComponent(download.key.messageHash, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            let extracted = try await frameExtractor.extractFrames(
                from: download.fileURL,
                durationSeconds: download.summary.durationSeconds,
                destinationDirectory: staging
            )
            guard !extracted.isEmpty else { throw PDDCustomerVideoError.invalidMedia }
            let frames = try extracted.map { frame in
                PDDCustomerVideoFrameManifest(
                    timestampSeconds: frame.timestampSeconds,
                    fileName: frame.localURL.lastPathComponent,
                    sha256: try Self.digest(frame.localURL)
                )
            }.sorted { $0.timestampSeconds < $1.timestampSeconds }

            let asset = AVURLAsset(url: download.fileURL)
            let audioName = "audio.m4a"
            var audioSaved = false
            var transcript: [PDDVideoTranscriptSegment] = []
            if (try? await asset.loadTracks(withMediaType: .audio))?.isEmpty == false {
                audioSaved = (try? await PDDCustomerVideoAudioExporter().export(
                    from: asset, to: staging.appendingPathComponent(audioName)
                )) == true
                let inputURL = Self.transcriptionInputURL(
                    stagingURL: staging,
                    audioFileName: audioSaved ? audioName : nil,
                    fallbackVideoURL: download.fileURL
                )
                transcript = await transcriber.transcribe(inputURL)
                    .sorted { $0.startSeconds < $1.startSeconds }
            }
            let transcriptText = transcript.isEmpty ? nil : transcript.map {
                String(format: "%.2f–%.2f秒：%@", $0.startSeconds, $0.startSeconds + $0.durationSeconds, $0.text)
            }.joined(separator: "；")
            let manifest = PDDCustomerVideoEvidenceManifest(
                schemaVersion: 2,
                messageHash: download.key.messageHash,
                durationSeconds: download.summary.durationSeconds,
                width: download.summary.width,
                height: download.summary.height,
                frames: frames,
                audioFileName: audioSaved ? audioName : nil,
                transcript: transcript,
                transcriptText: transcriptText
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(
                to: staging.appendingPathComponent("manifest.json"), options: .atomic
            )
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: final.path) {
                try FileManager.default.removeItem(at: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: final)
            }
            let finalFrames = frames.map {
                AutoReplyVideoFrame(
                    timestampSeconds: $0.timestampSeconds,
                    localURL: final.appendingPathComponent($0.fileName)
                )
            }
            let attachment = AutoReplyVideoAttachment(
                messageID: download.messageID,
                localURL: download.fileURL,
                sha256: download.summary.sha256,
                byteCount: download.summary.byteCount,
                durationSeconds: download.summary.durationSeconds,
                width: download.summary.width,
                height: download.summary.height,
                videoCodec: download.summary.videoCodec,
                audioCodec: download.summary.audioCodec,
                frames: finalFrames,
                transcript: transcriptText,
                transcriptSegments: transcript,
                diagnostic: transcript.isEmpty ? "没有可靠语音转写" : nil,
                audioLocalURL: audioSaved ? final.appendingPathComponent(audioName) : nil,
                manifestLocalURL: final.appendingPathComponent("manifest.json")
            )
            // Cache failure must not prevent this customer message from proceeding.
            try? saveReusableEvidence(attachment, download: download)
            return attachment
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func cacheURL(for download: PDDDownloadedCustomerVideo) -> URL {
        let digest = SHA256.hash(data: Data(download.summary.sha256.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return rootURL.appendingPathComponent(".content-cache", isDirectory: true)
            .appendingPathComponent(download.key.customerHash, isDirectory: true)
            .appendingPathComponent(digest + ".json")
    }

    private func reusableEvidence(for download: PDDDownloadedCustomerVideo) -> AutoReplyVideoAttachment? {
        guard let data = try? Data(contentsOf: cacheURL(for: download)),
              let cached = try? JSONDecoder().decode(CachedEvidence.self, from: data),
              cached.version == 1, cached.uid == download.uid else { return nil }
        let old = cached.attachment
        guard !old.sha256.isEmpty, old.sha256 == download.summary.sha256,
              old.byteCount == download.summary.byteCount,
              old.durationSeconds == download.summary.durationSeconds,
              old.width == download.summary.width, old.height == download.summary.height,
              old.videoCodec == download.summary.videoCodec, old.audioCodec == download.summary.audioCodec,
              !old.frames.isEmpty,
              let manifestURL = old.manifestLocalURL,
              let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(PDDCustomerVideoEvidenceManifest.self, from: manifestData),
              manifest.schemaVersion == 2, manifest.frames.count == old.frames.count,
              manifest.transcript == old.transcriptSegments,
              // An earlier permission denial or failed transcription is not a complete cache hit.
              old.audioCodec == nil || !old.transcriptSegments.isEmpty,
              old.audioLocalURL.map({ FileManager.default.fileExists(atPath: $0.path) }) ?? true,
              zip(old.frames, manifest.frames).allSatisfy({ frame, recorded in
                  frame.timestampSeconds == recorded.timestampSeconds
                      && frame.localURL.lastPathComponent == recorded.fileName
                      && (try? Self.digest(frame.localURL)) == recorded.sha256
              }) else { return nil }
        return AutoReplyVideoAttachment(
            messageID: download.messageID, localURL: download.fileURL,
            sha256: download.summary.sha256, byteCount: download.summary.byteCount,
            durationSeconds: download.summary.durationSeconds,
            width: download.summary.width, height: download.summary.height,
            videoCodec: download.summary.videoCodec, audioCodec: download.summary.audioCodec,
            frames: old.frames, transcript: old.transcript, transcriptSegments: old.transcriptSegments,
            diagnostic: "reused_verified_video_evidence source_message_id=\(old.messageID)",
            audioLocalURL: old.audioLocalURL, manifestLocalURL: old.manifestLocalURL
        )
    }

    private func saveReusableEvidence(_ attachment: AutoReplyVideoAttachment, download: PDDDownloadedCustomerVideo) throws {
        let url = cacheURL(for: download)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(CachedEvidence(version: 1, uid: download.uid, attachment: attachment))
            .write(to: url, options: .atomic)
    }

    private static func digest(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
