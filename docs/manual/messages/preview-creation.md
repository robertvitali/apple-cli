# apple messages preview-creation

Preview the recipients and first message for an iMessage DM or group. Never sends.

## Synopsis

```
apple messages preview-creation [flags]
```

## Description

Check the addresses and initial text for a proposed iMessage conversation. Repeat `--recipient` for a group. This read-only command never opens a composer, creates a chat or sends a message. It refuses `--execute` unless `--dry-run` also appears.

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

Preview a direct conversation

```console
apple messages preview-creation --recipient +12125550100 --service imessage --message 'Hello'
```

Check a group roster

```console
apple messages preview-creation --recipient +12125550100 --recipient alex@example.com --service imessage --message 'Hello everyone'
```

## Notes

Supply 1–32 distinct addresses or Contacts names and a nonblank message of up to 2,048 UTF-8 bytes. The encoded request is limited to 4,096 bytes. Use a phone number with + and country code or an email address. Name matching can be approximate. Check every resolved address. If `data.unresolved_recipients` appears, inspect its zero-based input indexes and rerun with explicit addresses. No preview is returned until all recipients resolve.

For one recipient, `data.preview.existing_dm.status` is `unique`, `ambiguous` or `absent`. Only a unique local match includes a chat GUID and ROWID. Groups return `not_applicable` because several group chats can have the same members. Use `messages resolve-group` to select an existing group.

Only DM previews check the local Messages database. Group previews skip chat lookup. Both use local Contacts data for names. It cannot establish iMessage availability, reserve a destination or guarantee which chat Messages would use. Creation requires a first send and remains unavailable. Sandbox mode requires one allowed recipient and labeled text.

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
