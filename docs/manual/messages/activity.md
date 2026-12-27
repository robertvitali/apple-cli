# apple messages activity

Inspect typing and Focus indicators in the open iMessage conversation.

## Synopsis

```
apple messages activity [flags]
```

## Description

Inspect the open iMessage conversation once. Use its newest saved message, a unique visible plain text bubble at part 0. Requires Accessibility access. This command never opens a conversation, sends a message or presses Notify Anyway.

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

Inspect activity with example row IDs.

```console
apple messages activity --chat-rowid 3 --message-rowid 42
```

## Notes

Only the last ten exposed transcript rows are inspected. Group activity may be incomplete. A label cannot establish who is typing or whether typing just started. A historical view, missing labels or unavailable evidence can leave either result `unknown`. Never interpret `unknown` as idle or Focus off.

## Output

The JSON `data` object includes `chat_rowid`, `message_rowid`, `typing`, `focus` and `reason`. `typing` is `typing_label` or `unknown`. `focus` is `notifications_silenced` for a silenced label paired with a notification override, `notify_anyway_available` for the override alone, or `unknown`. `reason` explains the observation or why the CLI could not verify it. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
