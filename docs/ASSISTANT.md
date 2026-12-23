# Native Finance Assistant

The iPhone owns tool execution, approvals, conversation checkpoints, and financial writes. The existing Finances backend authenticates the current CloudKit user, proxies Responses inference, and transcribes submitted dictation recordings. It does not mirror the journal or run unattended finance operations.

## Local testing — mock inference only

Never use real model inference for development, tests, verification, demos, or deployment checks, including against production endpoints. Existing API keys are not permission to make paid test calls.

Debug and Simulator builds block real chat, transcription, and receipt inference. Launch the isolated sample app with `--demo` to use `AssistantMockGateway`; no backend, API key, or provider connection is required. Mock history uses the isolated sample scope and must not be mixed into real account history.

```sh
xcrun simctl launch --terminate-running-process <SIMULATOR_UDID> \
  dev.gan.FinancesApp.iOS --demo --mock-ai
```

Existing demo data and mock history survive relaunch. `--reset-demo` resets only the disposable fixture. In Ask AI, “What is my Checking balance in Personal?” exercises the real local read tool with a deterministic mock response. `MOCK_SLOW_REPLY` provides a cancellable mock stream for follow-up tests. Photo uploads and dictation are simulated locally. Dictation uses a synthetic recording and fixed transcript without accessing the microphone or a provider.

**Ask AI** reopens the last active conversation when no more than 10 minutes have passed since leaving it, including after an app relaunch. After that it opens a fresh conversation with a centered welcome. **New Chat** always starts fresh. Restored chats keep their original journal context, and paused work waits for an explicit Resume. Leaving the app no longer pauses a reply at once: an inactive scene (notification shade, system prompt) keeps running, and the background finishes in-flight work on the short lease iOS grants, then checkpoints and pauses when that lease ends. A password-locked journal still pauses immediately. Existing conversations remain in **History**. Opening and closing an untouched welcome does not add an empty history entry. The transcript shows message bubbles and a thinking indicator, without an Actions disclosure. Answers render Markdown headings, lists, quotes, links, code, and tables; wide tables and code scroll horizontally inside the message. In **History**, swipe left for **Rename** or **Delete**. Renaming preserves the conversation's activity date and 30-day expiry.

Every model step receives the current device-local timestamp and time zone as transient context; it is not a visible message or a saved historical timestamp. New transactions, duplicates, and entries from templates use an explicit ISO timestamp with at least minute precision and an offset, or `date: "now"`. Missing dates default to `now`, resolved on the iPhone during execution. Date-only creation is rejected instead of silently saving midnight. Date-only search/report bounds and existing transaction dates remain supported, and replaying a committed action retains its original timestamp.

**Settings → Ask AI** and the chat's **Assistant Settings** open the same app-wide preferences. Unset model choices default to `gpt-6.3-astra` with medium reasoning; valid saved overrides are preserved. Model, reasoning, and instructions use a separate private iCloud preferences zone with an account-scoped local outbox. Synced settings restore after reinstalling with the same iCloud account; pending changes must finish syncing first. Sample-mode preferences remain local. Each new request snapshots current preferences; paused work keeps its original settings. Tap the microphone to dictate a single message, up to five minutes. The active status reads **Dictating**. Tap **Done** to transcribe with OpenAI, review or edit the appended draft, then tap Send. There is no voice conversation, audio playback, or automatic finance action. Failed uploads can retry the same recording; Cancel, backgrounding, account changes, or switching conversations discard it and reject late responses. Temporary audio is deleted after success or cancellation.

A browser mirror can be started with `npx --yes serve-sim@latest <SIMULATOR_UDID>`. Use the URL it prints; do not expose it on the network unless explicitly needed. On Xcode 27, native Simulator windows are managed through Device Hub.

## Verification

```sh
scripts/test.sh --smoke
scripts/test.sh -only-testing:FinancesiOSTests/AssistantTests
scripts/test.sh -only-testing:FinancesiOSTests/AssistantMarkdownTests
scripts/test-assistant-local.sh
ASSISTANT_UI_TEST=AssistantInteractionTests/testLocalHistorySwipeRenamePersists scripts/test-assistant-local.sh
```

The local UI command enables only deterministic mock tests, including streaming cancellation, tool execution, attachments, and termination/relaunch history recovery. It clears `OPENAI_API_KEY`, sets `FINANCES_DISABLE_INFERENCE=1`, and does not start or contact a backend. Select a Simulator with `ASSISTANT_SIMULATOR=<UDID>`. Normal CI/full-suite runs skip these optional UI scenarios; the release smoke selection stays small.

The web repository also provides:

```sh
node --import tsx scripts/export-native-assistant.ts --check ../FinancesiOS/App/AssistantContract.json
npm run check:server
npm run test:server
npm run build
```

## Contracts and recovery

- Protocol version 1 uses `mobile-assistant/options`, `mobile-assistant/step`, and `mobile-assistant/transcribe` under `/api/v1/`. Swift sees app-owned messages, tool calls/results, citations, and opaque user-signed continuation data, not SDK types.
- The bundled 44-tool contract is exported from the canonical web catalog. Native finance commands reuse `MobileLedgerStore` operations and exact decimal strings.
- Hosted tool search defers finance and conversation-title tools; only app context is eager. Discovery state stays in signed continuations, and discovery-only steps continue inference before local actions execute.
- SQLite `assistant_actions` commits action results in the same transaction as ledger/outbox changes. It is the authority after a lost reply. `assistant_history` contains local-only 30-day checkpoints. Neither table is part of CloudKit envelopes or portable finance backups.
- Replacing a receipt file and editing this and future occurrences of a series also stop for approval. The app adds these two checks itself (`AssistantTools.needsApproval`); the shared contract is unchanged.
- Receipt photos whose short side exceeds 1,600 pixels are sent to receipt analysis as smaller JPEG copies. Attached originals and PDFs are untouched.
- Pending intents must be durable before execution. Resume rechecks identity, current record revisions, and approval fingerprints. Cancel Remaining reconciles committed receipts before marking unfinished calls cancelled.
- Pausing stops new execution. Already-started atomic commits finish or roll back. A stopped run never implies an undo.
- Local identity verification precedes showing history. Gateway failure does not hide already verified local history. Account changes cancel and hide account-specific state.
- Dictation sends a bounded `audio/mp4` body (mono AAC/M4A, at most 3 MiB) to the authenticated backend, which calls `/v1/audio/transcriptions` with `gpt-transcribe` and returns `{version: 1, text}` in the original language. Audio is processed in memory without becoming a receipt or chat attachment. The app never receives an API key. Legacy server voice routes remain for older installed apps; this client has no WebRTC dependency.
- API reference: [OpenAI file transcription](https://developers.openai.com/api/docs/guides/speech-to-text). Recording uses [AVAudioRecorder](https://developer.apple.com/documentation/avfaudio/avaudiorecorder).
- Temporary uploads are separate from saved receipts. Expired chat uploads can be removed from historical inference context without deleting journal attachments or replaying saved edits.

## Validation limits

Simulator tests do not establish physical-device microphone, Bluetooth/AirPods, real iCloud account switching, or cross-device CloudKit delivery. Use synthetic recordings and local fixtures for hardware verification. Never invoke a real model for those checks. Latency targets are goals; the code records tool duration and does not claim measured production latency.

Production use requires deploying the compatible backend routes. Standard API keys remain server-side; `store:false` and disabled tracing do not promise zero provider retention.
