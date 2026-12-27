# apple messages state

Mark the open iMessage conversation read or unread, or mute or unmute its alerts.

## Synopsis

```
apple messages state <action> [flags]
```

## Description

Choose `read`, `unread`, `mute` or `unmute`. Use the local chat and message row IDs of a unique saved text bubble. Preview with `--dry-run` to check the saved target without opening Messages.

For `--execute`, keep that bubble visible in the open iMessage chat, put Messages in front and focus the empty message field. Give the CLI Accessibility access. The command reads the English Conversation menu and only presses a control if the requested state differs. Leave Messages untouched until completion.

## Options

- `<action>`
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

Preview muting a conversation

```console
apple messages state mute --chat-rowid 3 --message-rowid 42 --dry-run
```

Mark the open conversation unread

```console
apple messages state unread --chat-rowid 3 --message-rowid 42 --execute
```

## Notes

The change applies to the whole conversation. Marking read can send receipts. Marking unread cannot retract them. Muting changes Hide Alerts. Shared or ambiguous targets, unknown settings and unsupported menus stop the operation. In sandbox mode use an allowed DM and a labeled test message.

The menu and chat are checked in separate calls. A concurrent change can affect the wrong conversation or reverse the intended setting. If the result is uncertain, inspect Messages and `apple messages automation activity-status`. Never retry automatically.

## Output

The JSON `data` includes `chat_rowid`, `message_rowid`, `action`, `dry_run` and `result`. Preview returns `would-check-conversation`. Execution returns `already-satisfied` or `verified` with the observed `unread` and `muted` values. A verified change includes `operation_id`. Observations describe this Mac only. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
