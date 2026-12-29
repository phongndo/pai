# Pai state machines

**A session can outlive its worker. A turn can outlive its caller. A native
Stop hook only says the harness emitted Stop.** Use the turn receipt to
decide what finished.

## One mailbox, one active turn

```mermaid
stateDiagram-v2
    [*] --> queued
    queued --> running : claim oldest
    queued --> cancelled : withdraw
    queued --> failed : initial setup failed or command revoked
    running --> cancelling : stop
    running --> terminal : result or loss
    cancelling --> terminal : result or loss
    state "done / failed / incomplete / cancelled / uncertain" as terminal
```

[SQLite](src/store.odin) guards inserts and transitions and allows at most
one running or cancelling turn per mailbox. [Dispatch](src/acp.odin) claims
the next eligible turn in the transaction that made it runnable. **Commit
precedes the harness write.** A crash on either side of that write can look
identical. Recovery marks claimed work `uncertain` and keeps unclaimed work
queued on established sessions. No terminal turn can run again.

| Observation | What the caller can conclude |
| --- | --- |
| `accepted` | The receipt exists. A matching keyed retry can return it even after completion. |
| `cancelling` | Pai requested cancellation. An ordinary completion can still win. |
| `done` | The driver observed success. Verify the requested artifacts separately. |
| `failed`, `cancelled`, `incomplete` | Inspect the reason and any partial result. Side effects may remain. |
| `uncertain` | Inspect the workspace and native history before deciding whether to submit new work. |

## What survives restart

| Owner | Transition and invariant |
| --- | --- |
| [Daemon](src/daemon.odin) | Acquire the private directory lock → listen → migrate and recover in one transaction → accept requests. A competing starter exits. SIGTERM wakes the poll loop, closes admission and retires workers. |
| [Session](src/store.odin) | `starting → idle` publishes the native ID. A failed first launch becomes `failed` and fails queued handoffs. An established session goes `offline` on release or loss. A loadable session can return to `starting` with the **same** ID. Failed reload returns to `offline`. |
| [Visible status](src/store.odin) | The oldest live ticket takes precedence over an active turn, then the stored session status. The live tickets expire on restart. Queued count and active reference are derived. |
| [Lineage](src/coordination.odin) | Resolve names in the physical workspace. Creation fixes the parent, name and root budget charge. A managed caller can create children only under itself. Release and failure do not refund the charge. |
| [Admission](src/limits.odin) | Check retry receipts before worker and queue capacity. Starting, connected and retiring processes occupy worker slots. A dormant mailbox holds no process or poll slot. Capacity errors leave existing work intact. |
| [Retry keys](src/mailbox.odin) | Missing → committed with original receipt → same receipt on a match, `key_conflict` on changed input. Creation keys belong to workspace and sender. Turns and [notifications](src/events.odin) have separate key spaces per destination and sender. |
| [Resume and wake](src/settings.odin) | Explicit resume loads the saved ID and can release a backlog. Offline `--wake` needs a key, clean release, successful last turn, empty queue and plain prompt. It commits the new queued turn before reporting acceptance. Inspect the queue if reload fails. |
| [Context](src/mailbox.odin) | One completed unpruned prompt → packet up to 12 KiB with source, workspace, clipped request and result, and selected notes → first queued turn in a fresh session. A Codex fork instead requires a settled persistent thread from the same executable and creates an independent thread. |
| [Pruning](src/limits.odin) | Operator closes the worker → retains the requested recent history → clears up to 64 eligible bodies and their turn events per call. Status, keyed fingerprints and receipts survive. Queued and uncertain turns stay intact. |

## When the daemon waits

[Each client](src/daemon.odin) enters `Reading`. It can reply immediately or
enter **one** of the following states. `Writing` sends one reply, then the
connection retires. Reading and writing each have a 10 s deadline. Client
loss ends the subscription. It cannot withdraw an accepted turn.

For `new --async`, commit the same session, first turn and retry receipt as
ordinary `new`. After launch the client moves directly to `Writing`.
The worker still performs the full setup. A retry resolves the stored ref
before admission checks. `wait` observes the original turn, including setup
failure or cancellation while it was queued. Client mode never changes
the creation key signature.

For a [streamed reply](src/result.odin), only `Writing` can own a result
cursor. Pai freezes headers, turn IDs and byte lengths at request time.
A pending turn with an empty result stays empty in that snapshot. Each
successful socket write advances the send offset. Only after the queued
bytes drain can Pai encode the next window or move to the next row.
An exact reply with more than 64 KiB left may acquire a read-ahead
buffer on refill. A hit requires the same turn and a byte range covering
the entire next window, including any lookahead. A miss rechecks the
stored size. The client returns its slot when dropped, including after
a write failure or disconnect. No SQLite handle crosses a poll.
The last queued window releases the dependency on its row. Pruning a
batch that still backs a cursor returns `session_busy` before any deletion.
A failed refill closes only that reader without a completion marker.
The ten-second deadline covers the entire write, including partial writes.

| Client state | Ends when |
| --- | --- |
| `Starting` | Setup succeeds or fails under the worker's 60 s setup deadline. |
| `Releasing` | The closing child is reaped. Reload is blocked while it closes. |
| `Discovering` | A command list arrives, including an empty list, or the worker disconnects. |
| `Observing` | A scoped event page is ready. Only unfiltered subscribers need tool updates. |
| `Waiting` | A pinned turn finishes, its mailbox needs input, or the worker goes offline. |

Discovery, event subscriptions and turn waits can time out with exit 4. Waiting for turns returns 0 for
`done`, 5 for other terminal outcomes or offline work, and 6 for a live ticket.
Batch collection returns 0 for a page of outcomes. Check each item's status.
Blockers interrupt the batch and preserve the original targets for retry.
An event page returns 0 even if it describes failure. The [Zsh client](src/pai.zsh)
can fall back to the [executable](src/ipc.odin) before writing. After a lost
mutation reply, inspect the receipt or reuse the original key.

### Remote invocation

[Routing](src/remote.odin) resolves one destination from `--host` or a
qualified address. A local command goes straight to the local runtime.
A remote invocation goes through the following steps.

1. Reject mixed hosts and managed identities. Map the caller's physical
   workspace below HOME or use an explicit target directory.
2. Send one bounded request over SSH. Only the target resolves the program,
   sets the launch environment and calls its daemon. An absent workspace
   fails before launch.
3. Check the complete JSON reply and exit status. Qualify Pai addresses and
   leave native data untouched. A lost mutation reply is `delivery_uncertain`.
   Inspect or retry with the same key on the original host. There is no
   automatic rerouting, replay or local fallback.

### How wait-any avoids deadlock

```text
A waits for B or C      B waits for A      C waits for A      → wait_cycle
A waits for B or C      B waits for A      C waits for A or D → allowed if D can run
```

[The check](src/coordination.odin) pins the caller's active turn and up to
64 exact target receipts. A queued target depends on its current FIFO head.
If that head needs a decision, `ref` identifies the ticket's turn and
`requested_ref` preserves the original target. Neither receipt is consumed.
Represent a wait for all targets as one dependency per unfinished target.
A wait for any ready subset needs one exit across all its targets.
Remove each wait with at least one independent exit. When a turn has no
remaining waits, it becomes an exit for others. Reject a new wait if its
caller remains blocked. Old waits cannot bind to the caller's next turn.
This covers active managed turn waits. Give external work, operator waits
and event subscriptions their own deadlines.

| Signal | Transition and recovery |
| --- | --- |
| [Event cursor](src/coordination.odin) | Scan after the supplied sequence → return up to 50 matches in order. A filtered subscription can advance its private scan. Persist the returned cursor only after processing the page. Replay depends on retained history. |
| [Direct children](src/coordination.odin) | A terminal child turn marks its parent for a durable check. On the next drain or restart, emit `children.settled` if no direct child has queued or active work. Clear the candidate. Later child completions schedule another check. |
| [Completion delivery](src/collect.odin) | Running parent opts in → subscription pinned to original parent and child turns → parent succeeds and becomes idle, child settles → consume and enqueue once in one transaction. Child cancellation or failed setup suppresses delivery. Parent interruption, disconnect or restart drops pending subscriptions. Pending reports defer idle release. |
| [Notification](src/events.odin) | Record up to 4 KiB → emit `message.received`. No inference or wake occurs. An ordinary send enters the turn queue. |
| [Permission](src/acp.odin) or [question](src/questions.odin) | Unique live RPC → temporary ticket → operator selects one offered one-time choice or answers the ordered questions. Withdrawal, cancellation, completion and disconnect clear tickets. Restart loses them. Duplicate live RPC IDs disconnect the worker. |

## Inside one live worker

[Initializing → Opening → Idle → Running → Idle](src/daemon.odin).
Only `Running` and `Cancelling` carry a turn. The 5 s cancellation deadline
takes precedence over driver deadlines. Transport loss or an expired active
deadline retires that worker and makes the dispatched outcome uncertain.

| Stage | What allows progress |
| --- | --- |
| [Opening](src/opening.odin) | Initialize the selected driver, create or load a session and confirm identity. ACP offers v2 and accepts v1 or v2. Replay during load cannot enter a new answer. [Selection](src/settings.odin) advances through setup, model and effort as needed. An unsupported or unconfirmed choice fails setup. |
| [Commands](src/acp.odin) | Pending → advertised list or explicit empty list. Recheck a queued slash command after reload. Missing list → `Awaiting_Commands` for up to 3 s → recheck or go offline with the queue intact. A revoked command fails only that turn. |
| [ACP v1](src/foreground.odin) | Prompt reply → RPC error or explicit stop reason. `end_turn` succeeds unless the turn ends on a standalone ACP quota warning chunk (`quota_exceeded`). A malformed reply loses the worker. |
| [ACP v2](src/foreground.odin) | Join three signals in any valid order. Insertion ID must match the user echo and foreground activity must go working → idle. Ignore initial idle. Allow 60 s after activity ends to reconcile. A rejection waits out active work. Conflicting identity disconnects. Standalone ACP quota warning messages on `end_turn` fail with `quota_exceeded`. A missing final reason gives `incomplete`. |
| [Codex](src/codex.odin) | Start acknowledgement and turn ID → matching `turn/completed`. Interrupt waits for an ID. Only one steer can be pending on an acknowledged prompt. Matching reply → steered or failed. Treat an unmatched request as uncertain. |
| [Claude](src/claude.odin) | Accumulate fault and interrupt acknowledgement → check result identity, subtype, error flag, result text and stop reason. Interrupt acknowledgement alone cannot finish the turn. |
| [Pi](src/pi.odin) | Prompt acceptance and `agent_settled` can arrive in either order. `agent_end` can precede retries. Map the last assistant stop, abort, failure or missing/partial answer to the outcome. |
| [Compaction and usage](src/native.odin) | Idle Codex and Pi sessions can accept a compaction turn. Codex correlates native turn completion. Pi checks the compact reply. Context reports are optional and tied to a turn. A billing total cannot replace a window estimate. |
| [Retirement](src/process.odin) | Idle expiry (default 600 s, 0 to disable) requires reload support and a `done` latest turn. Clean release closes input → after 1 s TERM → after 500 ms KILL if needed → reap. A broken transport takes the kill path immediately. |

## Three distinct integration lifecycles

| Surface | State and failure behavior |
| --- | --- |
| [Installer](src/skill.odin) | Inspect → absent, owned, current or conflict → dry run or recheck and change one file. Skill and Pi extension checksums detect edits. Only the exact unmarked Pi 0.5.0 extension is adopted. [JSON entries](src/bridge.odin) track ownership of file, container and event array in bits 1, 2 and 4. Uninstall preserves unrelated entries. Files can succeed independently. |
| [Native observer](src/presence.odin) | External payload → verify harness, event, workspace and ID → record hashed identity and last event. AGY may run from a matching hook configuration directory when `workspacePaths` corroborates `cwd`. Managed processes, malformed payloads, inputs above 4 MiB and timeouts at 3 s are skipped. An observation can never become a managed session. |
| [Pai callback](src/hooks.odin) | Registration starts `ready`. Matching events and outbox entries commit together. Claim the oldest sequence → `running` and dequeue in one transaction → launch pinned program. `ok`, `failed`, `launch_failed` and `timeout` allow the next claim. At most one run per registration and four globally. |
| [Interrupted callback](src/store.odin) | Interrupted claim → `uncertain` → pause. An external side effect may already have happened. Reconcile manually, then remove and register again if appropriate. Removal discards backlog. Running registrations cannot be removed. |

## Regression checks

[Black-box tests](tests/test.py) cover the SQL guards, wait graph, driver
ordering, permission races, installer conflicts, observer routing, recovery
and callback attempts. [Scale tests](tests/scale.py) kill the daemon with
up to 100 active and 100 queued turns. They check that each cancelled turn
stays cancelled, each interrupted turn stays uncertain and each queued turn
runs once after resume.
[Observer smoke tests](tests/observers.py) exercise installed CLIs without
model prompts. See the [validation notes](docs/support.md#live-checks-on-macos)
for coverage that required a real login.
