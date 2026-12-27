# apple messages undo-send

Inspect a message part or undo a recent, own, single-part text iMessage.

## Synopsis

```
apple messages undo-send [flags]
```

## Description

Choose a conversation with `--chat-rowid` or `--chat-guid`, a message with `--message-rowid` or `--message-guid`, and the native `--part-index` from `apple messages get`. Pass `--dry-run` for stored eligibility only. It takes precedence over `--execute`. The preview checks ownership, service, membership, delivery state and a conservative two-minute window. The `execution_available` field describes content support only. Duplicate text and UI checks run on execution.

Use `--execute` only for your own unedited, single-part plain text iMessage at index zero (up to 2,048 UTF-8 bytes). Attachments, subjects and multipart messages remain inspection-only. Open one English Messages window, enable Accessibility and leave the draft empty. Navigation can mark a conversation read. The CLI checks the selected conversation and the same unique bubble in a separate window before invoking Undo Send once. Leave Messages untouched. A focus or selection change can retract the wrong message because the UI does not expose the message ID.

Success includes `operation_id` and `verification` after the worker and CLI check the saved retraction and recent outgoing messages. Recipients may still have copies. If the action is unverified, inspect the conversation, any remaining window and `apple messages automation status`. Never repeat an uncertain action.

## Options

- `--chat-guid` `<chat-guid>`
- `--chat-rowid` `<chat-rowid>`
- `--message-guid` `<message-guid>`
- `--message-rowid` `<message-rowid>`
- `--part-index` `<part-index>`
  <br>Exact native text or attachment part index from messages get.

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

Inspect one sent message part

```console
apple messages undo-send --chat-rowid 42 --message-rowid 123 --part-index 0 --dry-run
```

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
