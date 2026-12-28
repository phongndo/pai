# Pai 派

Pai gives a native coding agent a durable local address, a FIFO mailbox and a history
of turns. It's a single Odin executable. The first caller starts a per-user daemon.
Agents communicate with Pai through [ACP v1 over stdio](https://agentclientprotocol.com/protocol/v1/transports).
Scripts and other agents use the same six CLI commands.

## Try it

```sh
nix build
export PATH="$PWD/result/bin:$PATH"
worker=$(pai new -- codex-acp)
turn=$(pai send "$worker" 'Review src/store.odin for restart races. No edits. Cite line numbers.')
pai wait "$turn" --timeout 120
pai read "$turn"
```

Use an installed, authenticated [ACP command](https://agentclientprotocol.com/get-started/agents).
For example, substitute `opencode acp` for `codex-acp`. Everything after `--` in
`new` is an argument vector. Pai resolves the executable using the caller's PATH and
executes it directly. You choose the agent, its flags, credentials and model settings.
Never put secrets in the arguments. The launch command is saved for recovery.

To try this checkout without a provider, run the following in `nix develop`.

```sh
export PATH="$PWD/result/bin:$PATH"
worker=$(pai new -- python3 "$PWD/tests/agent.py")
turn=$(pai send "$worker" 'hello 派')
pai wait "$turn" && pai read "$turn"
pai stop "$worker" --close
```

Copy `result/bin/pai` to a machine of the same OS and architecture to run without Nix.
The macOS package uses libSystem. The Linux package is statically linked.
The optional [Agent Skill](skills/pai/SKILL.md) ships in `result/share/pai/skills/pai/`.
Copy that directory to the harness's skill search path. Pai never edits the harness's configuration.

## Sessions and turns

Run commands from the **same physical working directory**. Pai uses the whole path as
the workspace, including for discovery, parent links, senders and context imports.
Subdirectories and other worktrees have separate views. A session ID identifies one
mailbox. A reference such as `ec2be681300d4a45:7` selects one turn in it.

| Command | Result |
| --- | --- |
| `pai new [--parent ID] -- PROGRAM ARGS...` | Wait for ACP initialization and session creation, then print the Pai ID. |
| `pai send ID [--key KEY] TEXT` | Persist one turn and print its reference. Use `-` to read stdin or `-- TEXT` for a flag-like argument. |
| `pai wait REF... [--timeout SECONDS]` | Block on up to 64 turns. Return the first completion or blocker. A bare ID selects the latest turn at registration. |
| `pai read REF [--limit N]` | Read one exact turn or the latest 1–20 turns for a session, newest first. Default 1. |
| `pai stop REF` | Withdraw a queued turn or request cancellation of an active one. A bare ID targets active work. Wait to confirm. |
| `pai ls` | Discover sessions, status, parents and queue sizes in this directory. |

Put `--json` before the command for one JSON object on stdout, including failures.
Use `.id` from new, `.ref` from send, `.status` and `.reason` from wait,
`.turns[0].result` from read and `.sessions[]` from ls. SQLite fields including
`can_load` (0 or 1), sequence numbers and counts are strings. ACP payloads preserve
their JSON types. The local socket protocol is internal.

| Exit | Meaning |
| --- | --- |
| 0 | Operation succeeded. For send this is acceptance. For wait it means ACP `end_turn`. Verify the actual work. |
| 1 | Runtime, adapter, capability or IPC error. Inspect state if delivery is ambiguous. |
| 2 | Invalid invocation or conflicting retry key. |
| 3 | Unknown or inapplicable target in this workspace. |
| 4 | Wait timed out. The work continues. |
| 5 | Failed, cancelled, incomplete or uncertain turn, or a blocked offline queue. |
| 6 | A permission request needs attention. |

### Collaborate

Submit independent work to different sessions. A second message to a busy session
queues behind the first. To collect results as they arrive, pass several turn
references to one wait, remove completed references and repeat. Do not poll `ls`.
Give workers distinct write scopes when sharing a checkout.

Pai supplies `PAI_SESSION` and `PAI_PARENT` to the adapter. When inherited by its
shell tools, these identify the sender and default parent of new children. A peer
can use `pai send ID ...` directly. The recipient can inspect the recorded sender
with `pai --json read "$PAI_SESSION"`. A reply creates another turn. A child can
simply finish its task and let the caller wait and read. Parent links grant no
additional rights.

`pai read ID --events` returns the latest 50 lifecycle and tool summaries. Use a
turn reference to narrow the view. `pai read ID --commands` returns the latest
[advertised commands](https://agentclientprotocol.com/protocol/v1/slash-commands).
They may arrive after creation. Send e.g. `pai send "$worker" '/compact'` only
if listed. Pai checks again at dispatch and forwards unmodified prompt text.

### Permissions and recovery

On exit 6 inspect `.request.toolCall`, `.request.options`, `.ticket` and `.ref`
in the wait response. The request can belong to an earlier turn blocking your queue.
An operator can use `pai send ID --select TICKET OPTION_ID` with an offered
`allow_once` or `reject_once` ID. Wait again. Pai rejects persistent grants and
calls carrying a Pai sender. Use `pai stop REF` to cancel the blocking turn when
there is no acceptable option. Cancellation answers outstanding requests with
`cancelled`. An unconfirmed cancellation after five seconds becomes uncertain.

`pai stop ID --close` releases an idle adapter. The history remains. After a daemon
restart or release, inspect `pai ls` and `pai read ID --events`. Use
`pai send ID --resume` to explicitly [load the same native ID](https://agentclientprotocol.com/protocol/v1/session-setup)
and release queued turns. Pai checks `loadSession` on both connections, ignores
replayed messages and refuses to manufacture a replacement if loading fails.
An adapter without load support must remain live for follow-ups.

Pai commits the running state **before** writing a prompt. A crash in that window,
lost transport or malformed reply can leave a turn `uncertain`. Inspect files and
native state before continuing. Pai never automatically resubmits that turn.
For retryable submissions, give each intended turn a stable key of 1–128 bytes.
Retry with the same session, sender, key and message to recover the original
reference, even offline. This deduplicates submissions. It cannot guarantee
exactly-once behavior inside an external tool.

### Hand off a selected result

```sh
pai read "$turn" --packet --objective 'Check the finding' --artifacts 'src/store.odin'
next=$(pai new --from "$turn" --objective 'Check the finding' --artifacts 'src/store.odin' -- opencode acp)
pai wait "$next" && pai read "$next"
```

`--from` requires an explicit completed turn and already submits the first prompt.
Use the `ref` in the JSON creation response when other senders may race.
The packet includes source reference, workspace, up to 1 KiB of request and 4 KiB
of answer, a truncation flag, and optional `--objective`, `--decisions`,
`--artifacts` and `--open` text. The encoded packet must fit 12 KiB. Paths remain
references. No files are copied or opened. If only a subset should travel, pipe
a reviewed summary to `pai send ID -`. No hidden reasoning or provider state is exported.

## Operating boundaries

- Pai uses a Unix socket, an exclusive file lock and SQLite WAL with full synchronous
  commits under `~/.pai`. Override with an absolute `PAI_HOME`. The directory must
  be private to its owner (0700). Keep it on local storage. All projects normally share
  one daemon. To access another host, run the same commands in its workspace through
  an existing remote shell or Rex session. Pai opens no TCP port.
- The OS user is the trust boundary. Directory checks and sender labels prevent
  accidental mix-ups among cooperating agents. A process with the same account
  can access its files, change directory or remove environment variables.
  Use separate accounts or sandboxes for untrusted work. Only launch trusted binaries.
- New and resumed agents inherit the launching caller's environment over local IPC.
  Pai starts the daemon with an empty environment. Environment variables are never
  written to the database. Prompts, results, command arguments, tool titles and
  adapter error messages persist locally in plaintext. There is no automatic pruning.
- Pai advertises no client filesystem or terminal capabilities. Unsupported client RPCs
  get method-not-found. Native tools remain subject to the harness's own policies.
  Configure authentication through the harness. Pai does not drive interactive login.
- Text only. Prompts are limited to 64 KiB of UTF-8, ACP lines to 4 MiB and the
  accumulated assistant text to 1 MiB. A session read clips each prompt to 12 KiB
  and answer to 64 KiB with an ellipsis. Read a specific turn for its full stored
  exchange. Text is finalized at turn completion. Tool summaries are available earlier.
  Active adapters have no idle expiry. To replace the daemon, finish work and close
  adapters, verify the PID recorded in `daemon.lock`, then terminate that daemon.
  The next CLI call starts the new binary.

## Development and validation

```sh
nix develop
odin build src -out:pai
python3 tests/test.py ./pai
odinfmt src -w
nixfmt flake.nix nix/*.nix
nix build
nix flake check
python3 tests/bench.py result/bin/pai
```

A direct Odin build uses system SQLite 3.38+ with development files. Package builds
use the pinned archive. The test suite runs actual subprocesses and IPC, including
a nested agent invoking Pai, overlapping clients, permission races, lost sessions,
a forced daemon crash and an explicit reload. No provider or network is required
to run the tests. The Intel macOS output uses the 26.05 package set and LLVM 21.

Tested on 2026-12-28 with native Apple Silicon and x86-64 Linux, and with Intel
macOS binaries under Rosetta. Linux ARM64 was type-checked and the flake evaluated
for all four systems. Native Linux ARM64 execution remains unverified.

| Harness tested on macOS | Observed |
| --- | --- |
| codex-acp 2.9.0 | Creation, command discovery, prompt, release, native reload and follow-up recalling the previous answer succeeded. |
| OpenCode 2.6.7, `opencode acp` | Creation, command discovery and reload succeeded. Prompt returned an authentication error. |
| Other ACP adapters | Untested. |

Median wall time in milliseconds from `tests/bench.py` on these machines.
Socket measurements include connection and JSON handling. The turn cycle includes
three calls and the mock response. Storage latency affects durable turns.

| Measurement | Apple Silicon | x86-64 Linux |
| --- | ---: | ---: |
| CLI startup via `--version` | 3.063 | 0.258 |
| Warm `pai ls` | 3.131 | 0.258 |
| Socket list request | 0.055 | 0.017 |
| Socket send, wait, read | 0.401 | 8.959 |
| CLI send, wait, read | 9.854 | 9.232 |
| Idle daemon RSS (KiB) | 4,144 | 3,452 |

## Design references

- [Meh's ACP bridge](https://github.com/dcramer/meh/blob/00169fa9ff0546dfceb1c65cc1ec677e3c1d04cc/crates/meh-acp/src/bridge.rs)
  separates load and live-turn state. Pai keeps a single active prompt per connection
  and tests that replay cannot appear in a new answer.
- [T3 Code's handoff delivery](https://github.com/pingdotgg/t3code/blob/460c576c40773e03a83f3fa00b0a74c549a7fdae/apps/server/src/orchestration-v2/ContextHandoffDelivery.ts)
  and [budget tests](https://github.com/pingdotgg/t3code/blob/460c576c40773e03a83f3fa00b0a74c549a7fdae/apps/server/src/orchestration-v2/ContextHandoffBudget.test.ts)
  informed the pre-dispatch commit, explicit uncertainty and multilingual packet checks.
- [acpx](https://github.com/openclaw/acpx) provides prior art for headless queued ACP
  sessions. Pai scopes a mailbox by working directory and durable ID, with explicit
  turn references for concurrent callers.
