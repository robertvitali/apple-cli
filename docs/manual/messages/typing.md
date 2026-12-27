# apple messages typing

Start, inspect or stop a bounded typing session in the open iMessage conversation.

## Synopsis

```
apple messages typing <action> [flags]
```

## Description

Choose `on`, `status` or `off`. Both `on` and `off` require explicit `--execute` for a live action. Use `--dry-run` for a read-only preview. `status` is read-only.

Keep one iMessage conversation open in front with the empty message field focused. Choose a unique, visible, saved plain text bubble at part 0. Accessibility access is required. Leave Messages alone until the command finishes. The worker inserts one space and checks the field again before clearing it. Another edit between those calls could be overwritten. No message is sent.

## Options

- `<action>`
- `--chat-rowid` `<chat-rowid>`
  <br>Exact conversation row from messages history.
- `--duration` `<duration>`
  <br>Seconds to hold typing, 1 through 10. Required for on.
- `--message-rowid` `<message-rowid>`
  <br>A unique visible text bubble (part 0, 12–2048 UTF-8 bytes) in this chat.
- `--operation-id` `<operation-id>`
  <br>Pending operation UUID returned by status. Required for off.
- `--session-id` `<session-id>`
  <br>Fresh UUID per session. Reuse only for that session's status and off.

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

Preview a session with example row IDs and a fresh UUID.

```console
session=$(uuidgen)
apple messages typing on --chat-rowid 3 --message-rowid 42 --session-id "$session" --duration 5 --dry-run
```

Start the session in the foreground.

```console
apple messages typing on --chat-rowid 3 --message-rowid 42 --session-id "$session" --duration 5 --execute
```

In a second terminal, set `session` to the same UUID. Run `status`, then set `operation` to the returned `operation_id` to request an early stop.

```console
apple messages typing status --chat-rowid 3 --message-rowid 42 --session-id "$session"
apple messages typing off --chat-rowid 3 --message-rowid 42 --session-id "$session" --operation-id "$operation" --execute
```

## Notes

Use a fresh UUID for every session. The duration is 1–10 seconds. Setup and cleanup take additional time. A pending operation may appear before it accepts a stop. Wait for the original `on` result. After an interruption or unverified cleanup, inspect the draft and run `apple messages automation activity-status` before considering recovery. Do not repeat the operation.

Direct chats require macOS 14 or later. Groups require macOS 26 or later. Other people may see typing dots. Local cleanup cannot confirm that they appeared.

## Output

The JSON `data` object includes `chat_rowid`, `message_rowid`, `session_id`, `dry_run` and `state`. Preview states are `would-check-open-composer` and `would-request-stop`. `status` returns `pending` with an `operation_id` or `no-matching-operation`. `stop-submitted` acknowledges the request only. The original `on` command reports `finished` with `operation_id` and `verification` describing local cleanup or a stop before insertion. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
