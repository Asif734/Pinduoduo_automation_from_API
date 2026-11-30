# Customer service automation from unread chat to reply and handoff

This engineering handoff describes the Pinduoduo macOS automation app in **v1.20, build 35**. Use it as a reference when building the same workflow for another chat app. The named source files are under `Sources/PDDAXReader`. Platform-specific examples use Pinduoduo, abbreviated PDD.

## 1. Architecture and ownership

```mermaid
flowchart TD
    A["Chat notification or periodic scan"] --> B["Find unread row or verified new message in open chat"]
    B --> C["Retain discovery task and verify conversation"]
    C --> D["Stage messages and freeze customer turn"]
    C -->|Unread capture still fails at 60 seconds| H["Verify chat and queue human handoff"]
    D -->|Photo or video| E["Resolve media and prepare evidence"]
    D -->|Text, emoji or product card| F["Freeze API request and submit generation job"]
    E --> F
    F --> G["Validate result binding and queue reply"]
    G --> I["Reopen correct chat, verify draft and press Send"]
    I --> J["Confirm delivery or keep it for verification"]
    I -->|API action reply_then_transfer| H
    H --> K["Choose agent, submit and verify handoff"]
```

- **The desktop adapter owns chat identity and UI actions.** It reads macOS Accessibility (AX), takes screenshots of the merchant window, and operates the selected conversation through a single foreground lease. It can revoke that lease on cancellation or timeout.
- **The scheduler owns per-customer work.** It records discovery, capture, generation, delivery, and transfer separately. Different customers can generate replies concurrently. The same customer has one active generation, and the app serializes foreground operations across customers.
- **The hosted API owns production reply generation.** The running app uses `PinduoduoV2ReplyGenerator` and polls hosted jobs. The local Codex CLI generator and per-customer CLI sessions are a separate implementation in the repo. Choose the generation adapter explicitly when porting.
- **Startup is gated.** The production app starts paused. Start requests permission and runtime checks, prewarms recognition services when configured, and checks hosted API readiness. The scheduler and AX observer start after preparation succeeds. Startup failure can therefore explain a complete absence of capture, even while the merchant app is open. A session lock prevents two automation instances from controlling the same merchant UI. Dry run keeps capture and generation available while disabling live send and transfer.

[Runtime assembly and startup](../Sources/PDDAXReader/AutoReplyViewModel.swift) · [Scheduler](../Sources/PDDAXReader/AutoReplyScheduler.swift) · [UI lease](../Sources/PDDAXReader/UIOperationLease.swift)

## 2. Unread red dot, chat selection, and discovery recovery

1. **Wake the scheduler.** An `AXObserver` listens for changes including value, layout, row count, and element creation. A notification is a hint to scan. The run loop normally ticks about every 200 ms when it has no longer operation. The idle discovery interval is about one second, with up to three faster discovery passes after an AX wake. Active UI work can delay these intervals.
2. **Pair screenshot pixels with AX rows.** Read the visible conversation rows and their screen frames from AX, then capture the full merchant window. Convert row rectangles to screenshot pixel coordinates using window origin and scale. Search around the avatar on the left of each row for a small connected red component. Work from the same row snapshot used for the coordinates.
3. **Filter out red avatars and unrelated icons.** The current detector requires a row at least 30 points high. Its color test uses red ≥ 185, green < 100, blue < 115, red minus green > 100, and red minus blue > 85. The component must fit the expected center, size, aspect ratio, fill density, and crop margins. For example, its center must be roughly 0.62–0.93 row heights from the left and 0.08–0.34 from the top, with width and height each 0.07–0.23 row heights. Tune these against screenshots of the target app at different scales and themes.
4. **Persist the signal before selecting the row.** The app records the locator, row occurrence, preview signature, first-seen time, and retry schedule. Selecting can clear the dot. The task remains discoverable until there is durable capture or another explicit resolution. The app tracks handled signatures to avoid processing the same visible unread state on every scan.
5. **Wait for the correct pane.** Press the AX row and resample while the pane loads. PDD can update selected-row CSS before it updates the message pane. Compare the selected row, pane identity, stable conversation ID when available, and known message ownership. A pane still showing another customer's history is a mismatch. The first selection readiness probe is capped at about 1.5 seconds. Retained tasks use retry delays of 2, 4, 8, 15, 60, and 180 seconds, with separate handling for the capture deadline.
6. **Recover from missing unread signals.** A verified, already-open and previously baselined conversation can reveal a new native customer message without a dot. The product-card path also admits a verified new card in a first-time open chat, covered below. An AX refresh can help when the tree is unhealthy. Refresh is optional when a usable snapshot already exists.
7. **Evaluate the 60-second capture handoff.** A retained unread task becomes eligible 60 seconds after first observation if a selection was attempted and capture still cannot complete. The app must verify the original selected customer and an eligible transfer control. A missing or contradictory target produces a deferral. A red dot missed entirely can leave no retained task and therefore no deadline to evaluate. A message already captured for generation uses the generation error path.

For a new app, keep the list detector separate from conversation verification. A screenshot can identify an unread row, while a stable chat ID or a verified message anchor establishes ownership. Record omitted, deferred, and conflicting cases separately so an opened pane is never mistaken for a captured turn.

[Notification listener](../Sources/PDDAXReader/AXNotificationWakeup.swift) · [Red dot pixel detector](../Sources/PDDAXReader/PDDRedDotDetector.swift) · [Pending discovery](../Sources/PDDAXReader/PDDPendingDiscoveryStore.swift) · [Discovery and capture driver](../Sources/PDDAXReader/PDDAXConversationDriver.swift)

## 3. Text, emoji, product cards, and quick message state

### Parse and stage messages

- **Use AX as the primary message source.** Walk chat message containers such as `onemsg`. Distinguish buyer and service bubbles, extract text, links, display time, and attachment placeholders. Keep the native ID such as `middlePanel_list_1795937090550`. Use structured fields and a stable fallback identifier only when native IDs are missing. Ignore avatars, toolbar labels, and ordinary UI chrome when extracting text.
- **Bind to a canonical customer.** Stable conversation IDs, exact native message IDs, and verified handoff boundaries are identity evidence. Masked names and sidebar positions help locate a pane, and can change. Record verified aliases when PDD exposes the same thread under different labels. Propagate the canonical customer into every media key, job, and API request. Preserve the message ID and original recorded payload and timestamp across retries where possible. A capture-time suffix would give the same upstream message a new identity.
- **Handle stale AX conservatively.** When unread is retained and the AX message fingerprint stays unchanged, the source selector can take three samples about 200 ms apart and then use tail OCR. OCR uses the chat region and tries to find a credible new buyer-side tail message. It stages a provisional message with a local ID and receipt. When native AX catches up, reconcile the two so the OCR text and native message do not each generate a reply.
- **Recover unread emoji with a native anchor.** When PDD exposes a verified newest buyer bubble with a native ID and an empty body, the app can use the matching unread row's preview for supported named or Unicode emoji. Preserve the preview text under the native ID. Media placeholders and unrelated list text are excluded from this fallback.
- **Recognize buyer product cards.** The parser finds `good-card` and reads the product ID, title, displayed price or promotion, and product link when exposed. The normalized card travels as a link/text message under the original bubble ID. The verified open-chat fallback can recover a new native card after the latest service reply even if unread detection missed it. For a customer with no baseline, the card must have a valid native timestamp from the last three minutes. Stored history, receipts, closed IDs, and already staged work suppress duplicates. A later AX read with fewer fields cannot erase an already captured link.

[Message parser](../Sources/PDDAXReader/PDDChatParser.swift) · [AX source selector](../Sources/PDDAXReader/PDDMessageSourceSelector.swift) · [OCR tail selection](../Sources/PDDAXReader/PDDOCRTailSelector.swift) · [Identity store](../Sources/PDDAXReader/PDDConversationIdentityStore.swift)

### Turn short messages into recoverable queue work

1. Write verified messages and the snapshot to the **capture inbox** before releasing the UI. Capture can resume from that inbox after a chat switch or restart. A receipt tracks stages such as captured, submitted, answered, or closed for each native message.
2. Keep service and customer rows in history. Build a customer-only actionable timeline and validate the previous prefix using a **cursor** made of event count and digest. Freeze the new turn with starting cursor, ending cursor, exact target message IDs, and an immutable revision. Older history can be included as context. For a recovered first-time product card, the card anchors the start of the turn.
3. Create or update the job for that customer. A burst such as «Hello», «printer jams», and a photo can be handled as a single captured turn when those rows are observed together. Later messages observed during active work can be saved as a pending supplement. The scheduler promotes or reconciles them when the current revision advances. Generation results are tied to their frozen revision so late results cannot replace a newer customer's draft.
4. Use a fast lane for verified text/link captures. The scheduler prioritizes ready replies, yields after a small number of send turns, and rotates among delivery, capture, and handoff. It periodically returns to discovery. Release the foreground lock before waiting for a hosted model, downloading a video, or transcribing it.

| State or record | What the next component can assume |
| --- | --- |
| Retained discovery | A row needs inspection. The message is still unconfirmed. |
| Verified inbox | The message body and ownership evidence are recoverable. |
| `queued` / `generating` | A particular customer revision is eligible for, or waiting on, the model. |
| `ready` / `sending` | A reply exists for that revision. The UI still needs to verify its recipient and delivery. |
| `completed` | The job finished its execution. Read `deliveryOutcome` and the separate transfer task to see what happened. |
| `sent` / `notSent` / `uncertain` | Delivery evidence for the reply. A verified transfer has its own outcome. |
| `quarantined` | This revision is parked after a terminal error or a safety check. Other customers continue. |

[Durable inbox](../Sources/PDDAXReader/PDDVerifiedCaptureInbox.swift) · [Message receipts](../Sources/PDDAXReader/CustomerMessageReceipts.swift) · [Timeline and cursors](../Sources/PDDAXReader/AutoReplyTimeline.swift) · [Job states](../Sources/PDDAXReader/AutoReplyModels.swift) · [Scheduler](../Sources/PDDAXReader/AutoReplyScheduler.swift)

## 4. Image capture and attachment ownership

1. Detect a buyer image bubble and retain its native message ID. During enrichment, reopen the verified chat and find the exact image inside that message. Scroll that message into view if necessary and reread AX before clicking.
2. Open the image preview using the fresh frame for that attachment. The preview resolver can read an original resource URL or follow the merchant's original-image save flow to a local file. Close the preview as part of the operation's cleanup.
3. Download or read the original image, validate its bytes and type, normalize it to a supported format, and compute SHA-256. The current downloader allows up to 20 MiB per image. Write a frozen copy for the exact job and native message ID. Preserve other text and media if one image fails. Carry the failure as a diagnostic and the message as an image placeholder when an attachment cannot be built.
4. Send the image as a media entry with `kind: "image"`. Its `messageId` must match the original user message, and its media ID appears in that message's `mediaIds`. When a turn has a photo and video, the request can carry the original photo and the video's sampled frames together.

[Image selection](../Sources/PDDAXReader/PDDAXImageSelection.swift) · [Preview resolver](../Sources/PDDAXReader/PDDAXImagePreview.swift) · [Image downloader](../Sources/PDDAXReader/PDDCustomerImageDownloader.swift) · [Frozen image store](../Sources/PDDAXReader/FrozenImageStore.swift)

## 5. Video capture, frame sampling, and speech

### Acquire the video and release the chat

1. Parse the buyer video bubble and retain its native message ID. Bind the transfer to the customer UID plus message ID. Locate the specific video in the verified chat. Reread the frame before each open attempt, especially after handling an image preview.
2. Take cache baselines and, when available, checkpoint the merchant browser's application-generated network log just before opening the video preview. The current PDD route first gives the network log **10 seconds** to produce a uniquely attributable playback request. It then gives the local Chromium cache **20 seconds**. If the log is unavailable, the cache path starts directly. Correlate newly seen resources with the current preview, validate media origin and format, and reject ambiguous matches. When porting, prefer an official attachment interface if the new platform provides one.
3. As soon as a verified source address is found, close the preview and release the foreground operation. Download and validate in the background. The transfer registry tracks ownership of both the work and the source address so another customer cannot claim the same newly observed address by accident.
4. Download into a temporary MP4. Validate the file signature, readable video track, and duration. Store the media locally with SHA-256, dimensions, duration, and audio/video metadata. The evidence store can restore a downloaded transfer after restart and reuse valid preparation artifacts when it has a matching content hash.

### Prepare the evidence

| Clip duration | Planned sampling with the standard 20-frame cap |
| --- | --- |
| Under 2 seconds | Up to 3 frames |
| 2–10 seconds | Round the duration up, with a minimum of 4 |
| Over 10 through 30 seconds | Round half the duration up, add 1, and use a minimum of 4 |
| Over 30 seconds | 20 frames |

- Space sample times evenly between the start and end insets. The inset is the smaller of 0.20 seconds and 10% of the duration. Use the midpoint for one frame. Suppress sample times less than 0.04 seconds apart. A 12-second video requests about 0.200, 2.133, 4.067, 6.000, 7.933, 9.867, and 11.800 seconds.
- AVFoundation decodes oriented JPEGs in sequence at 0.82 quality. Each frame has a timestamp and SHA-256. The frame ID includes the original video message ID, time, and JPEG hash. Frame sampling covers the clip without decoding and sending every frame.
- If the video has an audio track, export `audio.m4a` when possible. If export is unavailable, the recognizer can read the MP4. The current runtime uses Apple Speech with a `zh-CN` locale and a 45-second recognition timeout. The source can use SenseVoice as a fallback when its resources and runtime are available. Persist usable speech with relative timestamps. Frames can still be used when the clip has no audio or transcription yields no usable text.
- Video evidence preparation has a **90-second** deadline. Store the source file, frame files, speech evidence, and the manifest locally. The API receives sampled JPEGs and any transcript text. The MP4, M4A, and manifest remain local evidence.

### Return to the customer turn

Publish a durable media result keyed by customer and message. The scheduler joins successful evidence to the waiting batch. When address, download, or evidence preparation fails, settle that attachment and continue with the usable content. For a batch made entirely of failed videos, the app queues one local product-problem question selected from its fallback phrases. A batch with other useful content can still go through hosted generation. The media result is separate from the 60-second discovery handoff because the app already captured the original video message.

[Video preview and background transfer](../Sources/PDDAXReader/PDDVideoTransferArmer.swift) · [Network/cache address budgets](../Sources/PDDAXReader/PDDVideoNetworkCapture.swift) · [Frame extractor](../Sources/PDDAXReader/PDDVideoFrameExtractor.swift) · [Evidence and audio extraction](../Sources/PDDAXReader/PDDCustomerVideoEvidence.swift) · [Speech transcriber](../Sources/PDDAXReader/PDDAppleVideoSpeechTranscriber.swift) · [Video processing detail](PDD-video-processing.md)

## 6. Generation transport and per-customer CLI

### Live production route through the hosted API

| Operation | Current PDD endpoint and behavior |
| --- | --- |
| Readiness | `GET /api/codex/pinduoduo/v2/status` with the store ID. Startup checks platform and service readiness. |
| Submit | `POST /api/codex/pinduoduo/v2/replies`. HTTP 202 returns a hosted job ID and poll URL. |
| Poll | `GET /api/codex/pinduoduo/v2/replies/{jobId}`. Validate the job ID, platform, store, customer UID, and history version. |
| Delivery acknowledgement | `POST /api/codex/pinduoduo/v2/replies/{jobId}/delivery`. Persist and retry this independently of the UI operation. |

The client supplies the configured `X-Pinduoduo-Key` header. Keep secrets in the new system's credential provider. The example uses synthetic IDs.

```json
{
  "storeId": "support-example",
  "customerUid": "customer-a",
  "historyVersion": "batch-eeeeeeee-aaaa-4444-8888-eeeeeeeeeeee",
  "idempotencyKey": "eeeeeeee-aaaa-4444-8888-eeeeeeeeeeee",
  "messages": [
    {
      "id": "photo-1",
      "role": "customer",
      "text": "[图片]",
      "occurredAt": "2026-11-30T03:00:00Z",
      "mediaIds": ["image-1"]
    },
    {
      "id": "video-1",
      "role": "customer",
      "text": "[视频]",
      "occurredAt": "2026-11-30T03:00:01Z",
      "mediaIds": ["frame-1"]
    }
  ],
  "targetMessageIds": ["photo-1", "video-1"],
  "media": [
    {"id": "image-1", "messageId": "photo-1", "kind": "image", "label": "customer image"},
    {"id": "frame-1", "messageId": "video-1", "kind": "frame", "label": "video frame 0.200s", "timestampMs": 200}
  ],
  "replyInstructions": ""
}
```

- Freeze request bytes and new media files in the **generation outbox** before POST. Retrying an interrupted submission reuses the same local job ID, idempotency key, request, and media hashes. Store the accepted hosted job ID so restart can recover that job.
- Use JSON when there are no new binary files. Use multipart with a JSON `request` part and one binary `images` part per image or frame when there are files. File part order follows the media manifest. Already accepted media uses `referencedMediaIds`. The client limits a request to 50 new files, 20 MiB per file, 50 MiB of their combined bytes, and 55 MiB for the multipart body.
- Keep the original message as the target for a video. Add any transcript as derived customer text rows after that video, with source-video identity and timed segments such as `[1.200-3.400s] Printer feeds two sheets`. Preserve the original media linkage in the video row.
- The PDD sync ledger keeps canonical synchronized message and media fingerprints. Include every required target, plus a bounded set of recent unsent context rows. The builder applies a 48-hour context window and includes up to five unsynced context rows around the required entries. It keeps the server-facing `replyInstructions` empty because the hosted backend supplies the instructions.
- Poll asynchronously. While queued or processing, the current client waits roughly 1.5–3 seconds between normal polls. Treat transient transport failures with bounded backoff, keep recoverable jobs associated with their original hosted IDs, and record terminal code, rejection, or expiration separately. A completed result carries a validated binding, result digest, `reply_text`, `action`, and `transfer_reason`. The hosted path accepts `reply` or `reply_then_transfer`. The production scheduler uses the returned reply verbatim.

[Request and result contracts](../Sources/PDDAXReader/PinduoduoV2Contracts.swift) · [Frozen outbox and sync ledger](../Sources/PDDAXReader/PinduoduoV2Outbox.swift) · [HTTP client](../Sources/PDDAXReader/PinduoduoV2APIClient.swift) · [Hosted generator and polling](../Sources/PDDAXReader/PinduoduoV2ReplyGenerator.swift)

### Optional local Codex CLI route

The repository's local CLI adapter is `AutoReplyCodexGenerator`. Its behavior is useful if the new app needs generation on the worker machine. The deployed PDD desktop app uses the hosted route above. The client code establishes hosted job isolation; the hosted service owns its internal model process and session implementation.

1. Resolve and authenticate the CLI. Build a bounded prompt from the frozen turn, conversation history, and available evidence. The current local adapter limits the history window to 50 messages. Pass text through stdin and validated local images or video JPEGs as image arguments.
2. Start `codex exec` for a new thread or `codex exec resume <thread-id>` for a compatible customer binding. The adapter uses JSON event output, an output schema, and a per-turn result file. It launches a process per generation attempt. The saved thread survives between compatible turns.
3. Store one binding per canonical customer with thread ID, last-used time, history prefix checkpoint, prompt and knowledge fingerprints, and model settings. The local session registry has a one-hour lease. Rebuild or invalidate a stale, mismatched, or contaminated binding under the generator's retry policy. Keep the underlying customer history separate from the model session.
4. Validate the structured result before accepting it. Carry cancellation and timeouts through the subprocess and persist which turn was submitted. Route both generation implementations through the same result type and the same recipient and UI checks.

[Local CLI generator](../Sources/PDDAXReader/AutoReplyCodexGenerator.swift) · [CLI arguments](../Sources/PDDAXReader/CodexInvocation.swift) · [Per-customer bindings](../Sources/PDDAXReader/CodexSessionRegistry.swift) · [History checkpoint](../Sources/PDDAXReader/CodexHistoryCheckpoint.swift)

## 7. Send the reply to the correct customer

1. Confirm the job is ready and its revision is current. Bind the operation to the canonical customer UID and original target message IDs. Reopen that customer's chat and verify strong AX evidence. A stable conversation ID or expected native message ID can survive a masked-name change. Capture any new rows seen during verification for later processing.
2. Find a unique composer inside the active conversation. Write the validated reply, then read it back. Reread the tree and verify both the customer and the composer. Immediately before sending, check the customer again and locate the correct Send control in the current pane. If PDD exposes a platform wording warning, record the rejection.
3. Snapshot existing service-message IDs and persist a **commit intent** with delivery ID, customer UID, and reply hash before pressing Send. A proven failure before this boundary can be retried under the send policy. After the boundary, an interrupted or ambiguous result enters read-only reconciliation. This prevents a second click after a crash or a lost acknowledgement.
4. Confirm via one new service bubble matching the expected reply in the verified conversation. Record its native service-message ID. If there is no unique matching bubble, save an uncertain delivery result. A click or a cleared composer is insufficient proof of delivery.
5. Queue the hosted delivery acknowledgement independently, using the result digest and stable event identity. A confirmed event includes the actual sent text. An unknown event can be followed by a separate confirmed event after reconciliation. The acknowledgement outbox survives network failures and restart.

[Recipient verification](../Sources/PDDAXReader/PDDAXRecipientVerification.swift) · [Reply sender](../Sources/PDDAXReader/PDDAXReplySender.swift) · [Send attempt journal](../Sources/PDDAXReader/PDDTextDeliveryAttempt.swift) · [Hosted delivery outbox](../Sources/PDDAXReader/PinduoduoV2DeliveryOutbox.swift)

## 8. Transfer to a human agent

- **API-directed transfer:** `reply_then_transfer` creates a separate durable transfer task. Attempt the API reply first. The transfer can proceed when reply delivery is uncertain or the one send attempt did not reach the customer, provided the original conversation can be verified. A `reply` action takes the ordinary delivery path.
- **Capture-timeout transfer:** A retained unread discovery that still cannot capture after 60 seconds may transfer after verifying the original still-unresolved chat. The app checks for a readable new message and existing work before it runs this fallback. Hosted generation failures have a separate policy with selected terminal codes eligible for handoff.
- **Find the recipient:** Verify the original chat, open PDD's transfer dialog, and read its current actionable agent rows. Exclude `主账号` and the signed-in agent. Use round-robin order over the available rows. Advance the stored rotation after a confirmed transfer.
- **Submit with a durable receipt:** Capture the intended agent, current thread evidence, and baseline handoff notices before the first potentially submitting action. In some PDD layouts choosing the reason can submit directly. In others the adapter selects the reason and then locates the matching Send control. Refresh AX/OCR evidence when the menu changes and scope the control to the intended row.
- **Verify the result:** Require a new platform notice naming the expected recipient in the original chat's verified history. A closed dialog alone is ambiguous. The app releases the UI and schedules checks about 2, 5, and 10 seconds after submission. A saved attempt survives restart. If PDD hides the chat or it cannot be reopened with a stable locator, the unresolved attempt can require operator review.
- **Retry safely:** For `reply_then_transfer`, a proven pre-submit failure gets up to two retries 15 seconds apart. A fresh explicit rejection for that recipient and a verified original chat allow one alternate agent. An ambiguous submission goes to verification without another submit. On confirmation, close handled work for that conversation so old generation results cannot send after the handoff.
- **Handle incoming handoffs:** A platform notice addressed to the signed-in agent is separate discovery evidence, even without a red dot. Use the notice as the history boundary. Reply to post-boundary customer messages or use the prior context to acknowledge the new handoff once. A notice quoted inside a customer bubble is ordinary text.

[Transfer task scheduling and recovery](../Sources/PDDAXReader/AutoReplyScheduler.swift) · [Transfer executor](../Sources/PDDAXReader/PDDAXConversationTransferer.swift) · [Transfer menu](../Sources/PDDAXReader/PDDTransferMenuControls.swift) · [Incoming handoffs](../Sources/PDDAXReader/PDDAXIncomingTransfer.swift)

## 9. Persistence and diagnostics

| Data | What to retain in the new system |
| --- | --- |
| Discovery and identity | Pending unread evidence, retry deadlines, canonical IDs, locator hints, and verified aliases. |
| Capture and history | Per-customer history, staged inbox, immutable message IDs, source metadata, and capture/submission/delivery receipts. |
| Generation | Frozen revision, request JSON, idempotency key, accepted hosted job ID, and media fingerprints or file handles. |
| Delivery and transfer | The UI commit intent before each operation, a confirmed or uncertain result, and independent acknowledgement and transfer records. |
| Logs | Structured phase, timestamp, customer/job/message identifiers, result, proof type, and bounded diagnostics. Redact secrets and signed media URLs. |

PDD stores its production data under `~/Desktop/拼多多AX记录/自动回复`. Common evidence files include `pending-discovery.json`, `capture-inbox/`, `用户/<uid>/history-ax-first.jsonl`, `message-receipts.json`, `state.json`, `videos/`, `pinduoduo-v2-generation-outbox/`, `text-delivery-attempts/`, `pinduoduo-v2-delivery-outbox/`, and `logs/automation-steps.jsonl`. Treat the data as customer information. Use synthetic or redacted fixtures in a port.

| Symptom | Trace to find the stage that stopped |
| --- | --- |
| Chat opens, no generation | Unread retained → row selected → identity verified → inbox staged → nonempty frozen batch → generation dispatched. First AX observation by itself proves visibility. |
| 60-second transfer missing | Check whether an unread task was persisted, whether 60 seconds elapsed from first seen, and which target proof was available. |
| Video preview opens, no evidence | Check network log availability, address source, download, MP4 validation, frame extraction, and speech status separately. |
| API returns error | Inspect the frozen request, accepted hosted job ID, and the server's ordered status and error output. |
| Job says completed, no transfer | Read the reply delivery result, transfer task, selected account, submit checkpoint, and matching PDD handoff notice. |

[Runtime paths](../Sources/PDDAXReader/PDDRuntimeIdentity.swift) · [Atomic scheduler storage](../Sources/PDDAXReader/AutoReplyTransactionalStore.swift) · [Structured logs](../Sources/PDDAXReader/AutomationStepLog.swift)

## 10. Copyable implementation brief for a coding agent

> Build the workflow in this document for the target chat app. Prefer the platform's supported event, attachment, reply, and handoff interfaces when available. Put AX/screenshot selectors, chat opening, media preview, composer, and transfer controls behind the platform adapter. Reuse the identity, scheduler, durable outbox, send verification, and transfer state machine across platforms.
>
> First implement read-only discovery using redacted target-app fixtures. Prove that one unread event becomes one durable task and that the adapter can still resolve the right chat after a pane change. Add text, emoji, product cards, images, and videos. Freeze each customer turn with exact native target IDs, run one generation at a time per customer, and allow other customers to generate concurrently.
>
> Choose hosted generation or a local CLI adapter. Persist an immutable request and a separate delivery journal. Before every send or handoff, verify the live recipient and save intent. Treat an ambiguous action as observation-only on recovery. Add dry-run and replay tests before enabling customer-facing operations.

### Acceptance tests for the new app

- A red avatar or toolbar icon is ignored. A real unread dot maps to the correct row across window scales. The retained task survives the dot clearing when opened.
- A stale pane and two customers with the same masked nickname cannot cause a capture or reply for the wrong customer.
- A burst of short messages becomes the intended turn. Text, emoji, a product card with a missed dot, and an unreadable card each take their expected path. The same native message is submitted once after restart, with the recovered link intact.
- A photo plus video produces one correctly bound request when they are in the same frozen batch. Verify ordered frames, timed speech, usable frames without speech, preview closure after address resolution, and a single fallback after terminal video failure.
- While customer A's generation is delayed, customer B can be captured and replied to. A stale API result for an older revision cannot overwrite the current draft.
- After a crash before Send, a safe replay can resume. After a possible Send, recovery only looks for the posted bubble. A clear composer or a mismatched recipient never yields a confirmed delivery.
- An API `reply_then_transfer` attempts the exact reply first, skips the current and primary accounts, and still hands off after uncertain reply verification. Delayed confirmation survives restart without a second submission. Explicit rejection can select another eligible agent. The 60-second capture fallback requires the original verified customer.

[Discovery and recovery tests](../Tests/PDDAXReaderTests/PDDDiscoveryRecoveryTests.swift) · [Capture tests](../Tests/PDDAXReaderTests/PDDAXConversationDriverTests.swift) · [Hosted contract tests](../Tests/PDDAXReaderTests/PinduoduoV2IntegrationTests.swift) · [Send tests](../Tests/PDDAXReaderTests/PDDAXReplySenderTests.swift) · [Handoff tests](../Tests/PDDAXReaderTests/PDDAXConversationTransfererTests.swift)
