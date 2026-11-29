# PDD video processing and API upload

This describes the automatic reply pipeline in v1.19 (build 34) after PDD identifies a customer video. The app validates the downloaded MP4, samples up to **20 JPEG frames**, and transcribes the audio when speech recognition is available. The hosted Pinduoduo V2 API receives the frame images and any transcript text in the reply-generation request.

## 1. From the captured message to a local MP4

The app keeps the original PDD video message ID. Once it has the video address, it releases the foreground preview so download and processing can run in the background. It downloads to a temporary MP4, checks for an MP4 header, a readable video track, and a valid duration, then saves the validated video. The inspector also records file size, SHA-256, oriented width and height, and the video and audio codecs. [Download and validation](../Sources/PDDAXReader/PDDVideoTransferArmer.swift#L326) · [Video file inspector](../Sources/PDDAXReader/PDDCustomerVideoDownloader.swift#L13)

## 2. How the app extracts frames

The extractor calculates sample times from the video duration. It spaces them evenly from just inside the start to just inside the end, with an inset of the smaller of **0.20 seconds** and **10% of the duration** at each end. A single requested frame uses the midpoint. Sample times closer than **0.04 seconds** to the previous retained time are skipped. [Frame schedule](../Sources/PDDAXReader/PDDVideoFrameExtractor.swift#L5)

| Video duration | Planned frames with the standard 20-frame cap |
| --- | --- |
| Under 2 seconds | Up to 3 |
| 2–10 seconds | Round the duration up to a whole second, with a minimum of 4 |
| Over 10 through 30 seconds | Round half the duration up, then add 1, with a minimum of 4 |
| Over 30 seconds | 20 |

For example, a **12-second** clip requests 7 frames at about **0.200, 2.133, 4.067, 6.000, 7.933, 9.867, and 11.800 seconds**.

For each sample, macOS AVFoundation decodes an image in sequence. It respects the video's orientation and allows a frame up to **0.1 seconds after** the requested time. The app saves a JPEG at **0.82 quality** and labels it with the requested time. For example, the first sample above becomes `frame-01-000.200.jpg`. Each image has its own SHA-256 in the local manifest. [JPEG extraction](../Sources/PDDAXReader/PDDVideoFrameExtractor.swift#L45) · [Evidence manifest](../Sources/PDDAXReader/PDDCustomerVideoEvidence.swift#L107)

## 3. What happens to the audio

If the clip has an audio track, the app tries to export it to `audio.m4a`. Speech recognition reads that file when export succeeds and uses the original MP4 as its input otherwise. The installed build uses Apple's Speech recognizer with the `zh-CN` locale and a 45-second recognition timeout. The source also supports a SenseVoice fallback when its model and runtime resources are bundled. [Audio extraction](../Sources/PDDAXReader/PDDCustomerVideoEvidence.swift#L121) · [Speech recognizer](../Sources/PDDAXReader/PDDAppleVideoSpeechTranscriber.swift#L51) · [Runtime configuration](../Sources/PDDAXReader/AutoReplyViewModel.swift#L548)

The evidence preparation step has a **90-second deadline**. If speech recognition returns no usable text, the JPEGs still qualify as video evidence. The app stores the MP4, JPEGs, any exported audio, and a `manifest.json` locally. [Preparation deadline](../Sources/PDDAXReader/PDDVideoTransferArmer.swift#L367) · [Local evidence files](../Sources/PDDAXReader/PDDCustomerVideoEvidence.swift#L131)

## 4. What goes to the hosted API

When video evidence is ready, the scheduler attaches it to the captured message batch and queues reply generation. A batch can carry both a customer photo and video frames. Photos use `kind: "image"` and frames use `kind: "frame"`. Each file is linked to the PDD message it came from. [Batch admission](../Sources/PDDAXReader/AutoReplyScheduler.swift#L783) · [Media mapping](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L427)

The app freezes the request and its media files in a local outbox, then sends one `POST /api/codex/pinduoduo/v2/replies`. With new images, the request uses `multipart/form-data` with one JSON part named `request` and one binary part named `images` per file. Frame binary parts contain JPEG bytes. Media the server has already accepted is referenced by ID and reused. A request with zero new files uses a JSON body. [Outbox media handling](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L539) · [HTTP submission](../Sources/PDDAXReader/PinduoduoV2APIClient.swift#L109) · [Multipart format](../Sources/PDDAXReader/PinduoduoV2APIClient.swift#L368)

The JSON connects each frame's `messageId` to the original video message and records its position in milliseconds as `timestampMs`. The video row keeps its original text, such as `[视频]`, and has the frame IDs in `mediaIds`. The app calculates each frame ID from the original message ID, requested timestamp, and JPEG SHA-256. The excerpt below shows one frame with illustrative IDs.

```json
{
  "targetMessageIds": ["middlePanel_list_1700000000000"],
  "messages": [
    {
      "id": "middlePanel_list_1700000000000",
      "role": "customer",
      "text": "[视频]",
      "occurredAt": "2023-11-14T22:13:20.000Z",
      "mediaIds": ["frame-example"]
    }
  ],
  "media": [
    {
      "id": "frame-example",
      "messageId": "middlePanel_list_1700000000000",
      "kind": "frame",
      "label": "video frame 0.200s",
      "timestampMs": 200
    }
  ]
}
```

When a target video has a transcript, the app adds derived customer text rows immediately after the video row in `messages[]`. The text identifies the source video and includes timed speech such as `[1.200-3.400s] 打印机卡纸了`. The target list still points to the original PDD message. The hosted API receives the speech as text. The original MP4, exported M4A, and local manifest are local evidence files. [Transport history](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L315) · [Transcript formatting](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L587)

The client accepts at most **50 new media files**, **20 MiB per file**, and **50 MiB of combined file data** for one request. The complete multipart body has a **55 MiB** limit. The server returns a hosted job ID with HTTP **202**, and the app polls that job for the generated reply. [Media limits](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L458) · [File size validation](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L550) · [Hosted job polling](../Sources/PDDAXReader/PinduoduoV2ReplyGenerator.swift#L55)

## Where to verify a specific video

| Location under the automation data directory | What to look for |
| --- | --- |
| `videos/transfers/<customer-hash>/<message-hash>/` | Validated MP4 for the original message |
| `videos/evidence/<customer-hash>/<message-hash>/` | Timestamped JPEGs, `manifest.json`, and `audio.m4a` when exported |
| `pinduoduo-v2-generation-outbox/<local-job-id>.json` | Frozen request JSON, uploaded file records, and hosted job ID |

[Video storage paths](../Sources/PDDAXReader/PDDVideoTransferArmer.swift#L252) · [Outbox records](../Sources/PDDAXReader/PinduoduoV2Outbox.swift#L17)
