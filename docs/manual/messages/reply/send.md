# apple messages reply send

Send text or one file to an exact thread in a direct or group iMessage chat.

## Synopsis

```
apple messages reply send [flags]
```

## Description

Eligible DM and group replies send by default. Preview with `--dry-run`. Leave Messages untouched. The CLI checks thread and draft before Return (text) or Send Message (file). Even chooser confirmation can be uncertain. Check saved replies. Never resend. Unwitnessed DMs need one chat selector (`--chat-guid` or `--chat-rowid`) and one message selector (`--message-guid` or `--message-rowid`). Witnessed replies need the saved chat GUID, root GUID (`--message-guid`), native part, child GUID (`--witness-reply-guid`) and all participant handles.

## Options

- `--body` `<body>`
  <br>Reply text. Must be nonempty and no more than 2048 UTF-8 bytes. Mutually exclusive with --file.
- `--chat-guid` `<chat-guid>`
  <br>Conversation GUID from chat.guid.
- `--chat-rowid` `<chat-rowid>`
  <br>Local conversation ROWID from chat.ROWID.
- `--expected-handle` `<expected-handle>` *(repeatable)*
  <br>Saved participant phone or email. Repeat for every participant in a witnessed thread.
- `--file` `<file>`
  <br>One attachment to send to the selected thread. Sending requires an empty clipboard. Mutually exclusive with --body.
- `--message-guid` `<message-guid>`
  <br>Saved message GUID. For a witnessed reply, select the thread root.
- `--message-rowid` `<message-rowid>`
  <br>Local message ROWID from message.ROWID.
- `--part-index` `<part-index>`
  <br>Native Messages part index. Required to send a reply.
- `--witness-reply-guid` `<witness-reply-guid>`
  <br>Stored GUID of an existing child reply in the selected root thread. For witnessed replies, pass the root with --message-guid and its part with --part-index.

## Inherited options

- `--dry-run`
  <br>Preview a write/destructive operation without performing it (always wins — over --execute, APPLE_DRY_RUN, and any surface default).
- `--execute`
  <br>Explicitly perform the write (write-model-v2 domains execute by default; this also overrides APPLE_DRY_RUN and any remaining dry-run defaults).
- `-h`, `--help`
  <br>Show help information.
- `--test-mode`
  <br>Engage the opt-in SANDBOX: writes restricted to apple-cli-test-labeled items and self-only allowlisted recipients (APPLE_TEST_RECIPIENTS). Domains not yet on write-model v2 additionally require it (with APPLE_TEST_MODE=1) for live writes.
- `--text`
  <br>Emit human-readable text instead of the default JSON output.
- `--version`
  <br>Show the version.

## Examples

Preview a reply to a saved group thread

```console
apple messages reply send --dry-run --chat-guid 'iMessage;+;chat123' --message-guid 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE' --part-index 0 --witness-reply-guid 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF' --expected-handle '+12125550101' --expected-handle bob@example.com --body 'A reply to this thread'
```

Preview a sandboxed exact text reply

```console
apple messages reply send --chat-rowid 42 --message-rowid 123 --part-index 2 --body 'apple-cli-test reply' --dry-run --test-mode
```

Preview a sandboxed exact attachment reply

```console
apple messages reply send --chat-rowid 42 --message-rowid 123 --part-index 2 --file ./apple-cli-test.png --dry-run --test-mode
```

Execute a text reply

```console
APPLE_TEST_MODE=1 apple messages reply send --chat-rowid 42 --message-rowid 123 --part-index 2 --body 'apple-cli-test reply'
```

Execute an attachment reply

```console
APPLE_TEST_MODE=1 apple messages reply send --chat-rowid 42 --message-rowid 123 --part-index 2 --file ./apple-cli-test.png
```

## Notes

### Eligibility and preview

Use `--body` or one owned regular local `--file` (1 byte–25 MiB). `--text` controls output. Private copies keep the resolved filename (≤255 UTF-8 bytes, no slash, NUL or ASCII controls). Preserve unresolved copies.

UTF-8 limits are 1–4,096 bytes for targets and 1–2,048 for replies (no U+FFFC). Encoded requests including roster, IDs, witness and evidence must fit 4,096 bytes.

Sends require iMessage, `is_sent`, `error` and `cache_has_attachments`. Files also need GUID, filename and byte count.

Groups require a witness. Root and witness need 12–4,096 UTF-8 bytes each. Neither may contain the other’s bytes in order, even with gaps.

Send requires `--part-index` and an attachment-free target. DM preview can infer a whole-body part. Checks precede Reply, insertion, selection and Send. Bubbles lack GUIDs, so selection drift can misdirect replies.

Nested targets link directly to one root in the chat. Both need one part. Group previews show `participant_count`, DMs `participant_handle`.

Preview skips UI, journal and staging. Text previews can check frame size. File previews lack staged evidence and cannot. Unwitnessed group previews may resolve attached roots ineligible for Send.

Unwitnessed DMs need one matching text area, matching panel and no attachment. Competing text, missing links or unrelated archives can block sends. `reply-composer-archive-format` indicates an unknown header and `reply-composer-archive-typedstream` a readable header with unverified content. Witnessed scans reserve one of 32,768 linked rows for submission.

On failure, check for open choosers and drafts.

Uniqueness scans allow 250,000 rows, 384 MiB total, 2 MiB per value and 8 seconds within 30 overall. Files may need five scans plus group cleanup. Parent samples get five seconds each. Late version reads block Send.

Quoting the witness or DM target may cause ambiguity. Concurrent replies can exceed the row limit. Witnessed sends need a unique panel and one text part covering the whole root. After iMessage confirmation the field may say Reply or lack a label. Any explicit service must be iMessage.

### Submission risks

Leave Messages and the chooser untouched. A roster change can alter recipients. Typing can replace a draft or reply. Files added during focus checks can accompany text. Switching chats at Return can send another draft.

File sends require macOS 27.2.1 (26B131), Messages 1491.200.101.1.4 on disk and running, and an empty clipboard. Other builds refuse before Open (`reply-attachment-chooser-build-unverified`) but allow text, previews and reads. Clipboard checks inspect only items and types. Late copies can go undetected.

Only text insertion, text Return, Send Message and group cancellation have a 20 ms start limit. Chooser actions use the overall deadline. Go to Folder checks focus last. Return may confirm a changed path or reach another field. Before Open, the CLI rechecks selected columns and the sole exact URL. Changes during selection can stage a file over a new draft.

After Open, app and system focus must return to the reply field. The CLI checks the thread, single file, empty caption and private copy. Binding and outgoing-row checks bracket a focus read. Clipboard and database version checks follow final focus. Outgoing rows above the parent’s initial maximum or version changes since the scan block Send. Late commits, older edits or delayed sends can still cause duplicates.

The CLI invokes Edit → Send Message at most once and checks saved bytes and thread. Filenames may be hidden. Late input can redirect replies, swap files or add captions.

### Receipts and saved replies

Success requires worker acknowledgment, clean UI, two matching samples and a durable journal entry. Neither dates nor receipts prove origin, sync or delivery.

Receipts include the target, `sent_message_rowid`, `sent_message_guid`, `parent_message_guid` and `parent_native_part`. The `verification_source` depends on content.

- Text uses `ui_clean_state_and_database_correspondence`. Archived text must match, flags and joins must agree and files must be absent.
- Files use `ui_clean_state_database_correspondence_and_attachment_content`. The `attachment` includes `attachment_rowid`, `attachment_guid`, `attachment_filename`, `attachment_sha256`, `attachment_size` and `copy_cleanup`. A full-range archived attachment part, size and SHA-256 must match. Reencoding can block verification.

New rows need integer `is_sent = 1` and `error = 0`. Only the first sample allows 20 extra polls within budget.

Unwitnessed DM children require separate message and root checks, including root text and UTF-16 range. See `is_from_me`, `thread_root` and `root_is_from_me`.

Both samples require one outgoing row above the same global maximum, linked to the root and part. Immediate parentage remains unproven. See `observed_thread_originator`, `persisted_parent_matches_requested`, `reply_relationship` (`requested-target` or `thread-root`) and `verification`. Preview omits observations.

After panel, transport or journal errors, matches cannot exclude duplicates. Exit 69 can mean refusal or a saved reply without a receipt. Native file timing and clean acknowledgment remain unverified. Treat folder confirmation and Open as possible sends.

### Recovery

Never retry uncertain sends. Check the panel, thread, recent outgoing messages and `messages automation status`. Threads can omit unlinked sends. For an eligible mistake, verify the outgoing GUID before Messages Undo Send or Beeper’s `imessage-cli undo-send OUTGOING_MESSAGE_GUID`.

Non-handoff can leave a private copy. Worker refusal can leave a draft. Verify thread and payload before recovery, even without a response. Matches cannot prove causation.

Preview [automation recover](../automation/recover.md) with `--op-id OPERATION_ID --dry-run --acknowledge-possible-late-effects`. After inspection, replace `--dry-run` with `--execute` to clear the pending gate. Recovery leaves private copies in place.

Diagnostics can reuse two matches. Fresh reads get up to three seconds within the remaining action or eight-second post-ACK budget. Cancellation may skip checks. On timeout use `messages reply read`. Cleanup errors can leave saved replies pending.

Panels must offer AXCancel. The CLI never cancels DM panels. After group submission, UI and database checks may permit one cancellation of the retained empty panel before readback. Observed focus loss, panel loss or replacement, or draft contents veto closure. Late typing risks draft loss. Leave Messages untouched. No send retries.

File sends check clipboard emptiness before staging and in the worker. Previews skip both checks. Only recorded non-handoff or journaled success permits cleanup. Other outcomes can leave copies. Never send manually.

Receipts report `copy_cleanup: complete` or `copy_cleanup: incomplete`. For incomplete cleanup inspect `copy_directory` and automation status. The send remains verified. Leave the directory untouched. Detected replacements survive, but a same-user swap can race removal.

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../../reference/json-contract.md) and [exit codes](../../reference/exit-codes.md).

## See also

- [`apple messages reply`](./index.md)
