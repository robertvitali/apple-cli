---
title: Messages
---

# apple messages

iMessage / SMS — send, read, search.

## Synopsis

```
apple messages
```

## Subcommands

- [`activity`](./activity.md) — Inspect typing and Focus indicators in the open iMessage conversation.
- [`attachment`](./attachment/index.md) — Inspect or retrieve attachments from an exact Messages target.
- [`automation`](./automation/index.md) — Read or recover shared Messages automation state.
- [`chats`](./chats.md) — List named group chats (chat_identifier, display_name, last activity, participants).
- [`check-addressbook`](./check-addressbook.md) — Diagnose AddressBook *.abcddb access + required tables + contact counts.
- [`check-availability`](./check-availability.md) — Check (history-based) whether a recipient has iMessage, else SMS fallback.
- [`check-contacts`](./check-contacts.md) — Enumerate AddressBook contacts (count + sample number→name entries).
- [`check-db`](./check-db.md) — Diagnose Messages chat.db access + required tables.
- [`conversations`](./conversations.md) — List all conversations: 1:1 chats, named groups, and unnamed groups.
- [`create-conversation`](./create-conversation.md) — Start an iMessage DM or group by sending one message. Requires --execute to send.
- [`doctor`](./doctor.md) — One-shot health check: FDA + Accessibility + chat.db + AddressBook diagnostics.
- [`edit`](./edit.md) — Edit an eligible own sent text part and verify persisted content and history.
- [`event-streams`](./event-streams/index.md) — Inspect and retire local Messages event journals.
- [`find-contact`](./find-contact.md) — Fuzzy-search contacts by name/nickname; ranked candidates with confidence scores.
- [`get`](./get.md) — Read one message by exact conversation identity and exact message identity.
- [`history`](./history.md) — Read one conversation by exact chat GUID or local chat ROWID.
- [`notify-anyway`](./notify-anyway.md) — Explicitly request an alert for the newest quietly delivered outgoing iMessage in an open DM.
- [`preview-creation`](./preview-creation.md) — Preview the recipients and first message for an iMessage DM or group. Never sends.
- [`reaction`](./reaction/index.md) — Inspect or mutate an exact message reaction.
- [`recent`](./recent.md) — Recent messages across ALL chats in the last N hours (optionally by contact).
- [`reply`](./reply/index.md) — Read or send exact threaded replies in Messages.
- [`resolve-group`](./resolve-group.md) — Identify an iMessage group by saved GUID, group name, or participant roster.
- [`search`](./search.md) — Search messages: fuzzy (WRatio) + threshold + time window (or contains/exact).
- [`send`](./send.md) — Send an iMessage/SMS (sends on call; --dry-run previews).
- [`state`](./state.md) — Mark the open iMessage conversation read or unread, or mute or unmute its alerts.
- [`typing`](./typing.md) — Start, inspect or stop a bounded typing session in the open iMessage conversation.
- [`undo-send`](./undo-send.md) — Inspect a message part or undo a recent, own, single-part text iMessage.
- [`watch`](./watch.md) — Observe Messages changes as newline-delimited JSON and resume from a saved cursor.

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

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../reference/json-contract.md) and [exit codes](../reference/exit-codes.md).

## See also

- [`apple`](../index.md)
