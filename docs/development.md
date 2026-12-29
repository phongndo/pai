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
uv sync --locked
worker=$(pai new -- "$PWD/.venv/bin/python" "$PWD/tests/agent.py")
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

[Large results](../src/result.odin) encode up to 28 KiB of input per
dispatch. One lookahead byte keeps multibyte text intact. Headers may
include the requested prompt. The SQLite page cache target is 512 KiB.
After the first write drains, long replies can read four windows at
once. The daemon budgets 1 MiB of read-ahead buffers across all clients.
When that budget is in use, other readers continue one window at a time.
Each read-only blob closes before the next poll. Packets read at most
1,025 prompt bytes and 4,097 result bytes before clipping.

For streamed JSON, each window has a stack table of 127 encoded characters.
The encoder checks the full Unicode scalar before reusing its bytes.
Printable multibyte text can join a run of plain ASCII. The regular
Odin encoder handles escapes and invalid input. This table stores no
session data between dispatches. Retry signatures use the original encoder.

## Development and validation

The Nix shell provides Python, uv, Ruff and ty. Run `uv sync --locked` at the
repository root to create `.venv` with the versions in `uv.lock`. With
uv already installed you can also run the Python commands outside Nix.
The scripts require Python 3.13 or newer. Zsh is needed for integration tests.
Use `uv add --dev PACKAGE` to change development dependencies and commit
`pyproject.toml` and `uv.lock` together. Use `uv run --locked ruff format`
to format Python files and `uv run --locked ruff check --fix` to apply safe lint fixes.

`nix flake check` validates the uv lockfile offline and runs Ruff and ty
on the tests and packaging scripts. These sandboxed checks use tool versions
from `flake.lock`. Run the commands below to check the versions from `uv.lock`.

The Nix shell supplies `ols` for editors and `odinfmt` for formatting.
CI runs `nix flake check` on each platform. Its format check runs
`odinfmt` on a copy and reports the diff. Both build paths use the
[compiler flags](../nix/package.nix) for unused procedures, nil
dereferences, uninitialized variables and indentation, in addition to
`-vet`. Compiler warnings fail the build.

```sh
nix develop
uv sync --locked
uv run --locked ruff check
uv run --locked ruff format --check
uv run --locked ty check --error-on-warning
odin build src -out:pai
odin test src
uv run --locked python tests/test.py ./pai
odinfmt src -w
nixfmt flake.nix nix/*.nix
nix build
nix flake check
uv run --locked python tests/bench.py result/bin/pai --scale
uv run --locked python tests/bench.py result/bin/pai --jsonl
uv run --locked python tests/bench.py result/bin/pai --search
uv run --locked python tests/bench.py result/bin/pai --collection
uv run --locked python tests/bench.py result/bin/pai --memory
uv run --locked python tests/bench.py result/bin/pai --unicode
uv run --locked python tests/bench.py result/bin/pai --varied
uv run --locked python tests/bench.py result/bin/pai --pressure
uv run --locked python tests/bench.py result/bin/pai --pages
uv run --locked python tests/bench.py result/bin/pai --history
uv run --locked python tests/bench.py result/bin/pai --native
uv run --locked python tests/observers.py result/bin/pai  # optional installed CLIs, no model prompts
# Opt in to 10, 50 or 100 simultaneous mock workers (defaults to 100).
for n in 10 50 100; do uv run --locked python tests/scale.py result/bin/pai "$n"; done
```

The scale test opens workers from one ordered JSONL stream. It times
durable receipts separately from setup and work. With queues full, it
checks admission, cancellation and independent work, then kills the daemon.
After restart it checks every receipt and replays the completion feed through
the final `children.settled` event.

A direct Odin build uses system SQLite 3.38+ with development files.
The integration tests always validate JSON schemas. Sandboxed Nix tests
use the interpreter and `jsonschema` pinned in `flake.lock` so the tests
run without a network connection or a checkout-local environment.
The Linux package builds a smaller static archive from the pinned SQLite sources.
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
Native CI uses `uv run --locked --offline --no-dev` to package each
binary without fetching Python dependencies. The publisher uses the
runner's Python standard library to assemble the tested archives.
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
