# apple messages reply

Read a specific message thread or send a reply.

## Synopsis

```
apple messages reply
```

## Description

Read a specific reply thread by its conversation, root, and part. The send subcommand supports experimental exact replies. It sends text or one file in a direct conversation and can preview a reply to an exact iMessage group target.

## Subcommands

- [`read`](./read.md) — Read one native reply thread by conversation, root message GUID and part.
- [`send`](./send.md) — Send a direct reply or preview a group reply to an exact message.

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

Preview an exact text reply

```console
apple messages reply send --chat-rowid 42 --message-rowid 123 --part-index 2 --body 'apple-cli-test reply' --dry-run
```

Preview an exact attachment reply

```console
apple messages reply send --chat-rowid 42 --message-rowid 123 --part-index 2 --file ./apple-cli-test.png --dry-run
```

## Notes

Reply sends are experimental UI handoffs. Dry run resolves the exact selected target, its supported thread relationship, and sandbox policy without driving Messages UI or creating journal state; attachment dry runs also resolve the shared attachment source and preview the selected file path, basename and byte count without creating a draft copy. Execution requires `--experimental-ui-handoff`, the shared Messages automation journal, Accessibility trust and a direct one-recipient conversation. Outside test mode, a dry run can resolve an iMessage group with 1 to 32 identifiable participants. Group previews report only the participant count. Agent-run live writes must use the sandbox and target only operator-approved test recipients.

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../../reference/json-contract.md) and [exit codes](../../reference/exit-codes.md).

## See also

- [`apple messages`](../index.md)
