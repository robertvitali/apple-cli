# apple messages automation

Read or recover shared Messages automation state.

## Synopsis

```
apple messages automation
```

## Description

Inspect or explicitly recover the shared journal for Messages actions that use Accessibility.

## Subcommands

- [`activity-status`](./activity-status.md) — Read pending Messages automation state, including typing and Notify Anyway.
- [`recover`](./recover.md) — Explicitly recover a pending Messages automation operation.
- [`status`](./status.md) — Read pending Messages automation state.

## Inherited options

- `-h`, `--help`
  <br>Show help information.
- `--version`
  <br>Show the version.

## Examples

Read the shared automation state

```console
apple messages automation status
```

Preview explicit recovery

```console
apple messages automation recover --op-id 00000000-0000-0000-0000-000000000000 --acknowledge-possible-late-effects --dry-run
```

## Notes

The CLI serializes Messages UI operations across processes. A CLI started or adopted by macOS can run normally. If the CLI disappears, its worker stops. A request that already reached Messages can still take effect. Timeout, cancellation, failed verification or a crash after possible handoff can leave an unresolved operation that blocks later UI writes. Check status and inspect Messages before explicit recovery. Never repeat an uncertain action automatically.

The lock and journal use the macOS account home, even if a process overrides the home directory in Foundation. Before upgrading from a version that used a redirected home, stop older automation processes and inspect each previous journal with the old CLI under its original override. Resolve pending work before resuming. The new CLI does not read or move those redirected journals.

Keep one Messages instance open. Automation can bring Messages forward, change the selected conversation and move keyboard focus. Leave the desktop alone during an action. The CLI refuses ambiguous process identities.

## Output

`stdout` carries the JSON envelope; `stderr` carries human text. See [the JSON contract](../../reference/json-contract.md) and [exit codes](../../reference/exit-codes.md).

## See also

- [`apple messages`](../index.md)
