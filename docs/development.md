# Building and testing Pai

## Try it

```sh
nix build
export PATH="$PWD/result/bin:$PATH"
pai ls --harnesses --installed
worker=$(pai new codex)
turn=$(pai send "$worker" 'Review src/store.odin for restart races. No edits. Cite line numbers.')
pai wait "$turn" --result --timeout 120
```

Choose an installed harness and log in through its native CLI. Substitute `agy`, `fx`, `claude`, `pi` or
`opencode` to use another harness. Pai does not install harnesses or log you in.

To try this checkout without a provider, run the following in `nix develop`.

```sh
export PATH="$PWD/result/bin:$PATH"
worker=$(pai new -- python3 "$PWD/tests/agent.py")
turn=$(pai send "$worker" 'hello 派')
pai wait "$turn" && pai read "$turn"
pai stop "$worker" --close
```

Copy `result/bin/pai` to a machine of the same OS and architecture to run without Nix.
The macOS package uses libSystem and the system SQLite (3.38+). The Linux
package is statically linked, including SQLite. Packaged builds retain diagnostic
filenames without embedding temporary build directories or the Odin toolchain
path. Check the runtime closure with `nix path-info -Sh ./result`
and verify the build with `nix build --rebuild`.

## Runtime invariants

The [state machine map](../STATE-MACHINES.md) traces each transition, its
owner, what survives a restart and how to handle an ambiguous result.
It includes the [wait-any deadlock example](../STATE-MACHINES.md#how-wait-any-avoids-deadlock)
and the [different completion signals](../STATE-MACHINES.md#inside-one-live-worker)
used by each driver.

- [`main.odin`](../src/main.odin) selects the CLI or daemon. The daemon owns one
  poll loop and one SQLite writer. The socket queues connections during
  recovery. Request processing begins after the recovery transaction commits.
- Every driver uses the same [FIFO dispatcher](../src/acp.odin). SQLite allows
  one active turn per mailbox. Dispatch commits before writing a prompt.
  A stalled worker holds its own mailbox. A closed session has no process
  or poll slot.
- [ACP v2 insertion](https://agentclientprotocol.com/protocol/v2/prompt-lifecycle)
  acknowledges delivery. Pai checks message identity and waits for foreground
  activity to end. An initial idle snapshot cannot complete a turn. Pai
  implements a text-session subset and declines unrelated foreground work,
  detached tasks and full transcript replay.
- The [store](../src/store.odin) rejects illegal turn transitions, out-of-order
  callback claims and attempts to run an uncertain callback again.

The loop uses nonblocking sockets, independent pipes for adapter input and output,
bounded accept batches, reusable poll storage and cached statements with their
bindings cleared after each query. The daemon resets scratch storage after
each peer dispatch. Dirty session IDs belong to the poll batch. Long-lived
data owns its buffers. An event can
wake [waiters](../src/mailbox.odin) for its session without querying unrelated
mailboxes. Polling still scans connected descriptors. Worker and queue limits bound admission.
Memory, available file descriptors and storage also limit concurrency. SQLite commits share one writer.
Adjacent ACP, Codex, Claude and Pi tool notifications from the same 16 KiB read
share a transaction. Codex plan and token reports can join it. A response,
permission request or malformed frame ends the batch before the state transition.

[Large results](../src/result.odin) use a 28 KiB input window per dispatch
and a reusable output buffer per reader. A single lookahead byte keeps
multibyte text intact. Headers include the requested prompt and may take
additional space. The 512 KiB SQLite cache setting is a target. The daemon
opens and closes each read-only blob within one dispatch, so a slow client
cannot pin a database transaction. Packets read at most 1,025 prompt bytes
and 4,097 result bytes before clipping.

## Development and validation

```sh
nix develop
odin build src -out:pai
python3 tests/test.py ./pai
odinfmt src -w
nixfmt flake.nix nix/*.nix
nix build
nix flake check
python3 tests/bench.py result/bin/pai --scale
python3 tests/bench.py result/bin/pai --memory
python3 tests/bench.py result/bin/pai --pressure
python3 tests/bench.py result/bin/pai --pages
python3 tests/bench.py result/bin/pai --history
python3 tests/bench.py result/bin/pai --native
python3 tests/observers.py result/bin/pai  # optional installed CLIs, no model prompts
python3 tests/scale.py result/bin/pai  # opt-in, 100 real mock processes
```

A direct Odin build uses system SQLite 3.38+ with development files.
The integration tests use Python 3, jsonschema and Zsh from the development shell. The Linux
package builds a smaller static archive from the pinned SQLite sources.
The test suite runs actual subprocesses and IPC, including
a nested agent invoking Pai, overlapping clients, permission races, lost sessions,
a forced daemon crash and an explicit reload. No provider or network is required
to run the tests. Intel macOS uses the 26.05 SDK and LLVM 21 with the same
pinned Odin release as the other targets. Independent `nix build --rebuild`
comparisons matched on both macOS targets and x86-64 Linux.

Tested on 2026-12-28 with native Apple Silicon and x86-64 Linux, and with Intel
macOS binaries under Rosetta. The [0.6.0 release run](https://github.com/phongndo/pai/actions/runs/52409270932)
also passed the full suite natively on Intel and Apple silicon Macs and
on x86-64 and arm64 Linux. Each job tested the installer against valid and
damaged downloads.

## Design references

- [Meh's agent integrations](https://github.com/dcramer/meh/blob/35fcea8ae4b34ef9feecfa14b354bb9c798fee93/web/site/src/content/docs/docs/agents.mdx)
  show how the same client operation can have different effects during a turn.
  Pai always queues a follow-up and exposes cancellation separately.
- [T3 Code's provider boundary](https://github.com/pingdotgg/t3code/blob/643eb761b203fac931d0b580e3d66419881c0ec7/docs/internals/03_providers.md)
  separates generic ACP from dedicated drivers. Pai keeps native protocol
  details inside its built-in drivers and accepts third-party ACP commands
  without adding harness-specific logic to scheduling or IPC.
- [Meh's ACP bridge](https://github.com/dcramer/meh/blob/00169fa9ff0546dfceb1c65cc1ec677e3c1d04cc/crates/meh-acp/src/bridge.rs)
  separates load and live-turn state. Pai keeps a single active prompt per connection
  and tests that replay cannot appear in a new answer.
- [T3 Code's handoff delivery](https://github.com/pingdotgg/t3code/blob/460c576c40773e03a83f3fa00b0a74c549a7fdae/apps/server/src/orchestration-v2/ContextHandoffDelivery.ts)
  and [budget tests](https://github.com/pingdotgg/t3code/blob/460c576c40773e03a83f3fa00b0a74c549a7fdae/apps/server/src/orchestration-v2/ContextHandoffBudget.test.ts)
  informed the pre-dispatch commit, explicit uncertainty and multilingual packet checks.
- [acpx](https://github.com/openclaw/acpx) provides prior art for headless queued ACP
  sessions. Pai scopes a mailbox by working directory and durable ID, with explicit
  turn references for concurrent callers.

## Release

Update the version in `src/cli.odin`, `nix/package.nix` and `scripts/install.sh`.
Write `docs/releases/vX.Y.Z.md` and push the reviewed changes to main.
Wait for the four native jobs, then dispatch Release on main. It selects a
successful main CI run at the exact commit, checks its archives, prepares
the npm bundle and formula, attests the files, and publishes a GitHub release.
A retry can finish an unpublished draft for that commit. Published releases
are immutable to the workflow.

After publication, verify the attested release manifest and pin it on main.

```sh
gh release download vX.Y.Z --pattern release.json --dir nix --clobber
gh attestation verify nix/release.json --repo phongndo/pai --signer-workflow phongndo/pai/.github/workflows/release.yml --source-ref refs/heads/main
nix build .#pai-bin --no-link
```

Review the version and hashes, then commit `nix/release.json`. The flake's
default package builds this checkout. The overlay exposes `pkgs.pai`
for the pinned binary and `pkgs.pai-source` for the checkout.
