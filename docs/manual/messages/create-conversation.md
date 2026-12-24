# apple messages create-conversation

Start an iMessage DM or group by sending one message. Requires --execute to send.

## Synopsis

```
apple messages create-conversation [flags]
```

## Description

Start a direct conversation or group with one initial iMessage. Preview the addresses first. To send, replace `--dry-run` with `--execute`. Sending requires Accessibility access and one frontmost Messages window with an empty draft.

## Options

- `--message` `<message>`
  <br>Proposed first message (1–2,048 UTF-8 bytes).
- `--recipient` `<recipient>` *(repeatable)*
  <br>International number with +, email, or contact name. Repeat for each participant.
- `--service` `<service>`
  <br>Explicit service: imessage. No SMS fallback.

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

Check a direct conversation without sending

```console
apple messages create-conversation --recipient +12125550100 --service imessage --message 'Hello' --dry-run
```

Check a group without sending

```console
apple messages create-conversation --recipient +12125550100 --recipient +12125550101 --service imessage --message 'Hello everyone' --dry-run
```

## Notes

The preview accepts contact names, emails and international phone numbers. Execution requires phone numbers or exact contact names that resolve uniquely to phone numbers. A single existing DM can be reused. Select an existing group with `messages resolve-group`. In the test sandbox, use one allowed recipient and labeled text.

The command selects one matching mobile iMessage suggestion per phone number. It checks the full list, iMessage placeholder and exact text before Send. Unrecognized layouts or missing suggestions stop the command. Leave Messages alone while it runs. Messages can still drop a recipient, use another service or change a filtered conversation during submission. A failed command may leave a draft or a sent message. Do not resend. Inspect Messages and `messages automation status`. If you identify an incorrect outgoing message, use Undo Send in Messages immediately if it is still available.

Check `data.executed` even when `ok` is true. A dry run returns a preview, and an unresolved address can return `unresolved_recipients` even with `--execute`. Both return `executed: false` without sending. Only a verified send returns `executed: true` with `chat_guid`, `chat_rowid`, `message_guid` and `message_rowid`. The local database verifies the saved message and conversation membership. This does not establish delivery to another device or who created the conversation.

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
