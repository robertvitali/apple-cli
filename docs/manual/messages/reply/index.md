# apple messages reply

Read or send exact threaded replies in Messages.

## Synopsis

```
apple messages reply
```

## Description

Read or reply with text or one file by chat, root and part. Witnessed replies check roster and bubbles. Leave Messages untouched.

## Subcommands

- [`read`](./read.md) — Read one native reply thread by conversation, root message GUID and part.
- [`send`](./send.md) — Send text or one file to an exact thread in a direct or group iMessage chat.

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

Dry runs check target, thread and sandbox without UI, journal writes or copying. File previews show path, name and size. Sends need Accessibility, journal and verified chat. Test mode blocks group sends. Outside it, preview counts 1–32 identifiable members. Group sends require the roster and a reply witness. DMs can omit both. Agents must use the sandbox and send only to the operator’s own number.

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../../reference/json-contract.md) and [exit codes](../../reference/exit-codes.md).

## See also

- [`apple messages`](../index.md)
