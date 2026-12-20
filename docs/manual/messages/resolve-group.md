# apple messages resolve-group

Identify an iMessage group by saved GUID, group name, or participant roster.

## Synopsis

```
apple messages resolve-group [flags]
```

## Description

Inherited write flags never change this read-only lookup. Use the GUID across renames or the full case-insensitive name. Supply up to 32 participant entries across `--contact` and `--handle`. Use `--contact` for full names or nicknames and `--handle` for addresses. Long histories can time out. Have the operator choose among matches, newest first. Stop on roster changes or ambiguous threads.

## Options

- `--chat-guid` `<chat-guid>`
  <br>Saved conversation GUID to check.
- `--contact` `<contact>` *(repeatable)*
  <br>Whole Contacts name or nickname, case-insensitive. Repeat for each participant looked up in Contacts.
- `--group-name` `<group-name>`
  <br>Whole group display name, case-insensitive. Narrow matches with the full roster.
- `--handle` `<handle>` *(repeatable)*
  <br>Exact participant phone number or iMessage email. Together, --handle and --contact must cover the full roster.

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

Find groups by their complete Contacts roster

```console
apple messages resolve-group --contact Alice --contact Bob
```

Check a saved group and its membership

```console
apple messages resolve-group --chat-guid 'iMessage;+;chat123' --handle '+12125550101' --handle bob@example.com
```

## Notes

Require `data.status` = `matched` even on exit zero. Recheck GUID and all handles. Equivalent phone formats match. A GUID alone cannot confirm the expected roster. Agents must leave live group tests to the operator. Eligible `messages reply send` calls send automatically. Follow `guidance` for `choose_address`, `choose_chat`, `contact_unresolved`, `no_match` or `missing_guid`. See `contacts` for addresses. Each `candidates` entry has `chat_rowid` and `participants`, optionally `chat_guid`, `display_name` and `last_activity`. Duplicate GUIDs and invalid input raise errors.

## Output

Capture stdout for the JSON envelope. The explicit `--text` option replaces that envelope with human-readable output on stdout. In JSON mode, error envelopes also go to stdout. Supplemental diagnostics go to stderr. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple messages`](./index.md)
