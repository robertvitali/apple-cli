# apple messages notify-anyway

Explicitly request an alert for the newest quietly delivered outgoing iMessage in an open DM.

## Synopsis

```
apple messages notify-anyway [flags]
```

## Description

This explicit action can interrupt a recipient during Focus. Ordinary sends and replies never request it. Use `apple messages activity` for a read-only view of local Focus indicators. Unknown does not mean Focus is off.

Use the chat and message row IDs of the newest quietly delivered outgoing text in a direct iMessage chat. `--dry-run` checks the saved target without opening Messages or requesting an alert. Execution requires Accessibility, the unique bubble and Notify Anyway control visible at the end of the open conversation, and the empty message field focused.

## Options

- `--chat-rowid` `<chat-rowid>`
  <br>Exact conversation row from messages history.
- `--message-rowid` `<message-rowid>`
  <br>A unique visible text bubble (part 0, 12–2048 UTF-8 bytes) in this chat.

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

Check the saved target without notifying anyone

```console
apple messages notify-anyway --chat-rowid 3 --message-rowid 42 --dry-run
```

Explicitly request an alert for that message

```console
apple messages notify-anyway --chat-rowid 3 --message-rowid 42 --execute
```

## Notes

Ambiguous routing, a newer message, unsupported controls or a prior notification request prevent execution. Sandbox runs require an allowed DM and a labeled test message. Do not type or switch chats. The button is conversation-wide. A concurrent message or UI change between checking and pressing can redirect the action. An uncertain request may have interrupted the recipient. Inspect Messages and `apple messages automation activity-status`. Never retry automatically.

## Output

The JSON `data` includes `chat_rowid`, `message_rowid`, `dry_run` and `result`. `would-check-notify-anyway` means the saved message passed preview. `recorded-locally` includes `operation_id` and requires a new local notification marker on that message and disappearance of the button. Neither proves that the recipient received an alert. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
