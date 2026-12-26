# apple messages undo-send

Inspect one message part with --dry-run. Undo Send execution is unavailable.

## Synopsis

```
apple messages undo-send [flags]
```

## Description

Pass `--dry-run`, one of `--chat-rowid` or `--chat-guid`, one of `--message-rowid` or `--message-guid`, and the native `--part-index` from `apple messages get`. This command inspects stored evidence only. It cannot retract messages. The inherited `--execute` option cannot enable execution. Without `--dry-run` the command refuses the request, and supplying both flags still performs only inspection.

A successful inspection returns `chat_rowid`, `message_rowid`, `native_part`, `part_kind` (text or attachment), `stored_eligible: true`, `dry_run: true`, `executed: false` and `execution_available: false`. It checks ownership, iMessage delivery state, membership and a conservative two-minute time limit. It cannot tell whether Messages will offer Undo Send. An expired, ambiguous or unverifiable target returns an error.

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
