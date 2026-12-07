# apple messages reply read

Read one native reply thread by conversation, root message GUID and part.

## Synopsis

```
apple messages reply read [flags]
```

## Description

Reads the selected part of a root message and the replies linked to that part in the exact conversation. Use the chat GUID, thread-root GUID and native part index together. Index zero requires a complete native map of the root text because unindexed text can share that index. A fully mapped part can span several disjoint ranges. The root is repeated on each page. Replies are ordered by ascending local message ROWID.

## Options

- `--after-rowid` `<after-rowid>`
  <br>Return replies with local ROWIDs after this nonnegative value (default 0).
- `--chat-guid` `<chat-guid>`
  <br>Exact conversation GUID.
- `--limit` `<limit>`
  <br>Maximum replies to return (1–100).
- `--part-index` `<part-index>`
  <br>Native part index of the thread root (0–2147483647).
- `--root-guid` `<root-guid>`
  <br>Exact thread-root message GUID.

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

Read a specific thread

```console
apple messages reply read --chat-guid 'iMessage;+;chat123' --root-guid 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE' --part-index 0 --limit 25
```

## Notes

This command always reads, including with `--dry-run` or `--execute`. The default page size is 50. Each page uses one bounded database transaction. SQLite may create or update its write-ahead log or shared-memory file during a read. Message records stay unchanged. In a UTF-16 database, malformed membership records elsewhere can exhaust that budget even with `--limit 1`. A page fails if a reply it would return has a malformed link or cannot be assigned to one chat. A continuation cursor indicates another candidate. Following it can reveal an error on the next page. If a numeric GUID lookup finds over 32 candidates, the CLI reports that it exceeded the ownership check limit. An unknown chat or root GUID returns `not_found` (exit 65). Ambiguous root parts, conversation memberships or attachment ownership produce a validation error. The root must have a readable native archive. The CLI checks attachment GUIDs across the entire root against its database links and returns only the selected part’s attachment GUID, if present. This command returns local thread-root linkage. It does not establish an immediate parent for nested messages.

Each page returns `chat_guid`, `root_part`, the repeated `root`, and `replies` in ascending local ROWID order. Each message includes `message_rowid`, `message_guid`, `is_from_me`, and `attachment_guids`. The CLI verifies those attachment GUIDs against both the message archive and its uniquely owned database joins. If a reply has no archive, it reports any uniquely owned file edges separately in `join_only_attachment_guids` and leaves `attachment_guids` empty. An unreadable archive or a mismatch between the archive and its joined files fails the page. For a reply, stored text takes precedence over text decoded from its archive. A file-only reply with neither stored text nor an archive has an empty `body` string. An unavailable `body` is omitted. Pass `next_after_rowid` as `--after-rowid` for the same store and thread. The cursor resumes the query. Each page validates its own replies and can reflect newer changes. A page without a cursor is the last page in that observation.

## Output

By default, stdout carries the JSON envelope. With `--text`, stdout carries the human-readable result. See [the JSON contract](../../reference/json-contract.md) and [exit codes](../../reference/exit-codes.md).

## See also

- [`apple messages reply`](./index.md)
