# Pai guide

[Quick start](../README.md) · [Support](support.md) · [Development](development.md)

## Run a worker on another machine

Name a host or let the coordinating agent decide within your workspace rules.
The Pai skill defaults to local work, especially for uncommitted edits.
An independent review can run on a spare machine. A platform test can run
on a host with the right OS. Pai itself never schedules or moves sessions.

The target needs Pai, the harness and the intended checkout. The coordinator
can prepare the checkout when authorized and should verify the revision and
relevant edits before dispatch. Pai starts a local daemon on demand and
checks directory access. It never clones, syncs or verifies a repository.

**Rex workflows** use `rex hosts`, then `rex -S HOST`. Run ordinary Pai
commands inside the target checkout. Keep the host and directory with each
receipt for follow-ups. Skip `--host` and `HOST/ID` here. Both invoke OpenSSH
directly.

**When direct SSH is allowed**, use an SSH alias, a tailnet hostname or
`user@host`. Pai adds no network listener or host registry. By default,
local `~/code/app` maps to `~/code/app` on the target.

```sh
pai ls --host mini --installed
worker=$(pai new --host mini --key review-42 agy)
turn=$(pai send "$worker" --key check-42 'Review the queue code. No edits.')
pai wait "$turn" --result --timeout 120
pai stop "$worker" --close
```

- Addresses look like `mini/0123456789abcdef` and `mini/0123456789abcdef:7`.
  Keep them intact for follow-ups. `mini/@name` also works. JSON replies from
  the host include `host`. Native IDs, tickets, cursor values and message text
  retain their original meaning.
- For another layout, repeat `--host mini --cwd code/other` before the verb
  for **every** call. A relative directory starts at the remote home. An
  absolute path is also accepted. Use `--cwd` when the caller is outside HOME.
  The address identifies a host and session. Workspace checks still apply.
- One invocation targets one host. Wait on separate hosts concurrently from
  the caller. Parent links, forks, handoffs, event feeds and approvals stay
  on the selected host. A standalone agent or operator can dispatch remotely.
  A Pai-managed worker or hook cannot use this transport to obtain a fresh
  operator identity. Start a coordinator on the target for local delegation.
- The target needs `pai` and the harness on its noninteractive SSH PATH,
  an existing native login and a trusted host key. Pai uses the system SSH
  client in batch mode with forwarding disabled. Use OpenSSH connection
  sharing for frequent calls. Each invocation carries a single request over
  standard input. Blocking waits use one call. The target resolves tools,
  configuration and launch environment locally.
- Keep retry keys stable. A lost reply to `new`, `send` or `stop` may mean
  the operation already ran. Inspect the same workspace and host. An SSH
  disconnect does not cancel accepted work. For `workspace_unavailable`,
  prepare the directory before retrying. Remote setup, install and callback
  management remain separate from the six primitives.

## Install integrations

Run `pai install` for the picker, or name the targets. Each selected
harness gets the skill and, where supported, a passive lifecycle observer.
Use `pai install skill` to install only the skill. Setup runs locally without
starting the daemon, downloading packages, logging in or granting native trust.

```sh
pai --json install --list
pai install --all --dry-run
pai install codex claude pi
pai install zsh
pai install --all
pai uninstall zsh
pai uninstall claude
pai uninstall --all
```

`install integrations` is an alias. Both installers accept names, numbers or
`--all`. The latter selects detected native CLIs and Zsh on PATH.
`install skill --all` skips shell setup. `uninstall --all` also checks
paths for tools you have removed. Shared skill installation
and removal always require the explicit `shared` target. Press Enter on an
empty selection to cancel. For unattended use, pass targets or a selection flag.

`pai --json install --list` reports `.targets[]` with `target`, `detected`,
`path`, `status`, `bridge_path`, `bridge_status` and `bridge_events`. Installed
describes files on disk. Harness version, policy and trust still determine
which observers actually run. A conflict exits 1 with per-target results.
Other targets can succeed. Repeating an install is safe.

| Target | Skill directory | Passive observer |
| --- | --- | --- |
| `codex` | `$CODEX_HOME/skills`, default `~/.codex/skills` | [User hooks.json](https://learn.chatgpt.com/docs/hooks), review in `/hooks` |
| `claude` | `$CLAUDE_CONFIG_DIR/skills`, default `~/.claude/skills` | [User settings.json](https://code.claude.com/docs/en/hooks) |
| `pi` | `$PI_CODING_AGENT_DIR/skills`, default `~/.pi/agent/skills` | [extensions/pai.ts](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/extensions.md) |
| `agy` | `~/.gemini/config/skills` | [config/hooks.json](https://antigravity.google/docs/hooks/?tab=cli), start and stop |
| `fx` | `~/.fx/skills` | [~/.fx/hooks.json](https://github.com/vercel-labs/fx/blob/a76b6295cd9b8bae62dfe6bc279a92f611c1e109/src/hooks/config.zig), requires hook-capable FX |
| `grok` | `~/.grok/skills` | [hooks/pai.json](https://docs.grok.com/build/features/hooks) |
| `copilot` | `~/.copilot/skills` | [hooks/pai.json](https://docs.github.com/en/copilot/reference/hooks-configuration) |
| `opencode` | `$XDG_CONFIG_HOME/opencode/skills` | Skill only |
| `kiro` | [~/.kiro/skills](https://kiro.dev/docs/cli/skills/) | Skill only |
| `muse` | [`$XDG_CONFIG_HOME/muse/skills`](https://dev.meta.ai/docs/muse-code/extending) | Skill only |
| `shared` | `~/.agents/skills`, visible to all readers | Skill only |

The default XDG config root is `~/.config`. Keep `pai` on a trusted PATH
visible to the harness and restart the harness after setup. Some harnesses
also scan other tools' skill directories. Pai updates or removes only
checksum-marked copies of its [skill](../skills/pai/SKILL.md) and Pi extension.
For upgrades, Pai also recognizes the exact original 0.5.0 Pi extension.
It merges its own entries into strict JSON, preserving unrelated settings. Duplicate keys,
unsupported config formats, symlinks below HOME, unsafe permissions and
modified observer entries can cause a conflict. Review the files before
retrying. Uninstall leaves unrelated files, directories and Pai history intact.

### What observers see

```sh
pai ls --external
pai --json wait --project --event native.stopped --after 0 --timeout 60
```

A user-launched harness can report `native.started`, `native.stopped`,
`native.compacted` and `native.ended` where available. The observer ignores
Pai-managed processes, missing IDs, malformed input and payloads over 4 MiB.
The working directory must match the reported workspace. Antigravity can
also run hooks from that workspace's `.agents` directory or the user's
`~/.gemini/config` directory when `workspacePaths` confirms the reported
workspace. Pai records the event under the workspace in either case.
The observer sends a directory-scoped hash of the native ID, the harness
and the event to Pai. Prompts, answers and transcripts stay out
of this channel. The observer emits no model-facing text. It can start the
local daemon on the first event.

`ls --external` shows the last observation for up to 100 identities.
These signals are best effort. A stop can be a cancellation or failure.
An `ext-` ID has no mailbox or control rights. Use `pai new` for managed
work and check the exact receipt with `pai wait`.

## Call Pai from a program

Use an argument array with `--json` first. Capture stdout even for a nonzero exit.
`pai --json --help` lists commands, usage and exit codes. A turn reference stays
valid across processes and daemon restarts. `pai --schema` prints the bundled
[JSON Schema](../src/response.schema.json) without starting the daemon. Each JSON
reply includes `schema_version` (currently `1`). Accept extra properties within
a version. Nix checks validate the integration suite against the same schema.

```python
import json
import subprocess

def pai(*args, text=None):
    p = subprocess.run(["pai", "--json", *args], text=True, input=text,
                       capture_output=True)
    return p.returncode, json.loads(p.stdout)

code, receipt = pai("new", "codex", "--key", "reviewer-42", "--prompt", "-",
                    text="Review src/store.odin. No edits. Return a brief verdict and line references.")
if code:
    raise SystemExit(receipt["error"]["code"])
ref = receipt["ref"]
code, result = pai("wait", ref, "--result", "--timeout", "120")
if code == 0:
    print(result["result"])
elif code == 6:
    print("Ask the operator to inspect", result["ref"], result["ticket"])
else:
    print(ref, result["error"]["code"])
```

Keep `ref` when a wait times out and wait again. A turn retry key is local to a
session and sender. A creation key is local to a workspace and sender. Persist the worker ID with the key when retrying a send.
Use `stop ID --close` when finished with a live worker.

`new NAME --prompt TEXT` commits the mailbox, first turn and optional creation
key together. Human output is `ID:TURN`. JSON includes both `id` and `ref`.
A setup error can leave a failed turn with a receipt. Inspect it before
retrying. Repeat the same arguments and key to recover the receipt. Changing
the prompt under that key is an error. For a handoff use `--from` alone.
For a native fork or a slash command, create the session first and use `send`
after checking capabilities. `--objective` by itself labels a mailbox.

### Start independent workers together

Add `--async` to `new --prompt` or `new --from` to get the durable turn
reference as soon as the launch is admitted. This lets one client overlap
setup across workers. Use ordinary `new` to wait for setup and inspect
confirmed options immediately.

```sh
a=$(pai new agy --key queue-42 --async --prompt "Review queue ordering. No edits.")
b=$(pai new codex --key limits-42 --async --prompt "Review worker limits. No edits.")
pai --json wait "$a" "$b" --result --timeout 120
```

`accepted` confirms a receipt only. A process launch failure returns
`launch_failed`, including on a keyed retry. A setup failure such as an unsupported
model fails the turn before the prompt runs. Check `wait` on the exact ref
and `read ID --config` for confirmed settings. To cancel during startup, use
`stop ID:TURN`. Changing only `--async` on a keyed retry returns the same
identity and ref. Existing queue, delegation and worker limits still apply.

### Collect a batch

Keep the exact refs and checkout with each task. A group is a reusable label
within one physical directory. It grants no permissions and creates no parent
relationship. Use 1–64 ASCII letters, digits, dots, underscores or hyphens.
The first character must be alphanumeric, a dot or an underscore.
Set it at creation. Changing a group or report option changes the keyed request.

```sh
a=$(pai new codex --group batch7 --async --key review7 --prompt 'Check the diff for data loss. No edits.')
b=$(pai new agy --group batch7 --async --key tests7 --prompt 'Review the tests. No edits.')
pai --json read "$a" "$b" --progress
pai --json wait "$a" "$b" --all --brief --timeout 180
```

- A plain wait takes the first ready target. Add `--ready` to collect the
  currently settled subset, or `--all` to wait for every outcome. Both return
  `items` in input order, deduplicate resolved turn refs and count `remaining`.
  Remove received refs before waiting again. A batch page exits 0 even when
  an item failed. Inspect each status, reason and error. Use up to 64 refs.
- A pending ticket interrupts collection with exit 6. A queued offline worker
  returns 5. Set that mailbox aside or resolve the blocker, then retry using
  the original refs. Timeout 4 leaves the workers and their results intact.
  When a wait times out, `--ready` can still block if nothing has settled.
- `wait REF --brief` and `read REF --brief` include up to 1,024 UTF-8 bytes,
  retaining the beginning and end of a long answer. `result_bytes` counts the
  entire stored answer. `truncated` applies to the selected text. The projection
  is `final` for a native final reply and `last_message` for the last nonempty
  ACP 2 message. ACP 1 workers can write `[[pai-final]]` followed by a newline
  before their conclusion. The last such marker selects a `marked` answer.
  Otherwise expect an `excerpt`, which can include progress. Markers are
  worker-supplied. Verify the evidence. `wait REF --result` retains the full
  original answer. A pruned batch item carries `pruned` in place of text.
- For targeted evidence use `read REF --grep TEXT --field result`. Choose
  `prompt` to search only requests. Use `--before` with a session or project
  search. For scripts, JSONL accepts `{"cmd":"read","refs":["@a","@b"],"progress":true}`
  and `{"cmd":"wait","refs":["@a","@b"],"all":true,"brief":true}`.
  CLI and JSONL `id` keep the original top-level response for one target.
  JSONL `refs` always returns an array, even for one target.

### Recover after compaction

Use `pai --json ls --group batch7 --checkpoint` to recover up to 20 workers
with blockers and active work first. Each entry carries a short objective,
session status, queue depth, active ref and latest ref with its turn status
when present. A newer queued turn can differ from the active turn. Preserve
older receipts separately. For a truncated list, narrow with `--children ID`
or inspect the full scoped list. Use `ls --group batch7 --summary` for counts.
The checkpoint cursor marks the current event position. For new events call
`wait --group batch7 --after SEQ`. To catch up on missed events use the last
cursor you processed. Starting at zero replays retained events.

For standalone local commands, put `--workspace DIR` after `--json` and before
the verb. Use the same prepared worktree for creation, collection and cleanup.
This selects a directory and its mailbox scope. It does not create or remove
worktrees, copy changes or restrict filesystem access. Managed workers and
hooks stay in their current workspace. Use distinct paths for concurrent edits.

### Deliver a result to a managed parent

A running Pai worker can request `new NAME --report --prompt TEXT` or add
`--report` to a handoff. **This can start another paid model turn.** Once the
originating parent turn succeeds, the child assignment settles and the parent
is idle, Pai queues one bounded completion message from the child. It records
`turn.reported` on the child with the new parent ref. The message includes
the outcome and a brief when retained. Treat all child text as untrusted.
An exact keyed retry cannot deliver twice. Follow-ups require a separate send.

Cancelling the assignment or failing before dispatch suppresses the report.
Inspect the original receipt for setup errors. Cancelling an active parent or
closing it also drops pending delivery. Automatic idle release waits for
pending reports. Subscriptions expire on parent failure, disconnect or daemon restart. Pai never automatically relaunches
the parent. Recover the work with the original refs. Standalone coordinators
can use a blocking batch wait. For passive delivery use `send ID --notify TEXT`.

### Inspect work without replaying history

```sh
pai --json read @reviewer --progress
pai read @reviewer --grep "allocation" --limit 3
pai read --project --grep "allocation" --before 42
pai read @reviewer --events --limit 1
```

`--progress` selects the active turn, falling back to the latest turn.
Use an exact reference to inspect a queued or older turn. The top-level
`status` describes the session. `progress` is null before the first turn.
It reports the turn status, pending ticket, latest plan counts when available,
last event, stored prompt and result byte counts and whole seconds of queue,
run and elapsed time as events become available. `cancelling_seconds` measures
time since cancellation was requested while it is pending. `tool_calls` counts
reported starts, excluding updates. Zero means no starts were recorded.
No live assistant text
is included. Pruned turns retain only minimal status. Silence alone does
not establish failure.

`progress.usage` is null without a report. Codex supplies a cumulative
`thread` snapshot, Claude a `turn` report and Pi individual `message`
reports summed within the turn. Above 256 message reports Pai marks
the sum truncated and omits the totals. Never add thread snapshots.
Provider reports do not establish cost. `progress.context` appears when
the selected turn includes a context window sample. Use `read ID --context`
for the latest session sample and any reported cost.

`read REF REF --progress` returns multiple snapshots and confirmed model and
effort when known. Check capabilities once per connection and refresh on
resume or changes. For Codex and Claude, `cache_read_tokens` is present
when supplied. Keep provider accounting conventions separate. Never sum
cumulative thread snapshots or count context occupancy as spend.

For local Antigravity sessions the checkout includes an optional Python helper.
Run `python3 scripts/agy-usage.py ID:TURN ...` from the workspace, using the
absolute script path if necessary. It reads the requested Pai turn and the
matching native transcript under `~/.gemini/antigravity-cli/brain` locally.
It checks the final response against the end of the stored turn and prints
counters only by default. Add `--brief` to extract the first 1 KiB of that
verified final response, excluding earlier ACP progress text. Missing,
mismatched or ambiguous data returns null usage and exit 1.
These are recorded model inputs, cache reads and outputs across responses.
They do not establish cost. Pai itself never scans native transcript files.

When ACP agents send `usage_update`, `--context` reports the last known
window and optional `session_cost` with its original amount and unit.
[ACP v1](https://agentclientprotocol.com/protocol/v1/schema#usageupdate)
reports a snapshot. [ACP v2](https://agentclientprotocol.com/protocol/v2/schema#usageupdate)
allows partial updates and explicit nulls. Pai ignores v1 transcript replay
during load. Cost is cumulative across the session. Missing cost is unknown.
The `usage_events` capability refers to input and output token reports.

`--grep` searches stored prompts and results literally and case-sensitively.
Use a session by default. `--project` explicitly includes other sessions in
this physical directory. A page scans up to 64 turns newest first, stopping
after the turn that reaches 2 MiB of text. It returns one excerpt per matching
turn, preferring the prompt, with a reference, field and zero-based byte
offset. The needle can contain 1–256 UTF-8 bytes. Each excerpt adds at most
256 surrounding bytes. Results default to five matches and allow up to 20.
If `truncated` is true, pass `before` to `--before` on the same query, even
if the page was empty. An in-flight result becomes searchable once stored.
Search skips pruned bodies, tool events and provider internals.
On first startup after upgrading, Pai indexes existing unpruned turns by
mailbox and workspace. The index stores references, with no second copy
of prompts or results. Pruning removes the associated search entries.

`read ID[:TURN] --events` shows the newest 1–50 events, defaulting to 50.
For a blocking feed, call `pai --json wait ID --after 0 --timeout 60`. It returns 1–50
events in ascending sequence order and the last sequence as `.cursor`. Supply
that cursor to the next `--after` on the same mailbox. An empty page blocks.
Timeout leaves your cursor unchanged. To start at the current end, use the
newest `.events[0].seq` from `read ID --events`. A page can include other turns.
An event wait returns 0 on delivery, even for a failed turn. Use a turn wait for
the outcome and any live operator ticket.

### Batch local commands

Use `pai --jsonl` for repeated calls. Open one process in the intended
checkout. Send one JSON object per line and read one reply per line. For
example, with two existing workers, submit both turns before waiting.

```jsonl
{"cmd":"send","id":"@reader","key":"read-42","message":"Review the patch. Cite files and lines.","tag":"a"}
{"cmd":"send","id":"@tester","key":"test-42","message":"Run scoped tests. Summarize failures.","tag":"b"}
```

For new workers send `{"cmd":"new","harness":"agy","prompt":"Review the patch.","async":true,"key":"review-42"}`.
This lets setup overlap across independent sessions on one ordered stream.
A blocking wait still holds up subsequent lines.

Keep each successful `response.ref`. Substitute those exact values below.
A wait on several refs returns the first completion or blocker. Remove the
finished ref before the next wait. When an earlier ticket blocks a queued turn,
`ref` identifies the blocker and `requested_ref` identifies the queued turn.
Set aside that mailbox until the ticket is resolved. To collect in a fixed order, issue a
separate wait with `result` for each ref.

```jsonl
{"cmd":"wait","refs":["ID:41","ID:42"],"timeout":120,"result":true,"tag":"next"}
{"cmd":"read","id":"ID:41","progress":true}
```

- `pai --schema commands` describes the six local commands and typed fields.
  Use `true` for flags, decimal strings for cursors, and integers for counts.
  `new` accepts `harness` and optional `argv` for extra arguments, or `argv`
  alone for an explicit ACP program. For `send`, `select` and `answer` each
  take a two-string array of ticket and choice. Messages are literal strings.
- `pai --schema jsonl` describes each reply. Check `exit_code` and the normal
  `response` on **every line**. A `tag` of up to 128 bytes is echoed for
  correlation and defaults to an empty string. Use a `key` for deduplication.
  The process exits zero on normal EOF even after individual command errors.
- Records are newline-terminated UTF-8 up to 256 KiB each. Invalid or partial
  records produce errors without dispatch. Each request uses the caller's
  workspace and identity. Only accept requests from trusted code with the
  same authority, including permission to launch arbitrary local programs.
- Operations run in order. A wait or launch blocks subsequent records in that
  stream. Use `"async":true` on `new` with `prompt` or `from` to overlap
  initialization. Workers run independently. Drain replies as you write or use a
  separate stream for a long wait. A batch has no rollback. After a lost
  receipt, inspect state before retrying. Never replay an entire batch blindly.
- For new features use matching Pai versions on both ends. Finish active
  work and restart an older daemon if it reports `daemon_incompatible`.

## Faster calls from Zsh

`pai install zsh` adds a checksum-protected copy of the shell function to
`$ZDOTDIR/.zshrc`, defaulting to `~/.zshrc`. Open a new interactive Zsh
to use it. Zsh loads the function without running a process at startup.
Repeat the install after an upgrade. `pai uninstall zsh` removes the block
and preserves other edits. An edited block causes a conflict.

Pai leaves an existing manual loader (`manual`) and symlinks into the Nix
store (`managed`) untouched. For Home Manager, put the following loader
in `programs.zsh.initContent` after setting up PATH. It also works in an
existing shell or at the start of a non-interactive batch.

```zsh
eval "$(pai --shell zsh)"
```

The [shell function](../src/pai.zsh) opens the local Unix socket directly.
The daemon runs the same Odin argument parser, workspace checks and output
formatter. Each invocation owns its connection. A blocked wait leaves other
connections free. No helper process stays running. The function requires the
Zsh socket, stat and system modules. `whence -w pai` should print
`pai: function` when the integration is loaded.

The first call can still launch the executable to start the daemon. So do
`new`, `send --resume`, stdin sends, harness discovery and calls with long
socket paths. Batch and brief calls, group filters and checkpoints use the
executable to negotiate compatibility with the daemon. After writing to the socket, a lost response never triggers a
second submission. `pai --version` queries the running daemon when connected.
Use `command pai --version` to inspect the installed file. Use `unfunction pai`
to remove the integration. Release active adapters and restart older daemons
before enabling it.

### Startup measurements on Apple M4 Max

Median elapsed microseconds for a command in a running Zsh, with a warm daemon.
Each column is the median of four runs of 101 samples. The baseline was built
from `9b0cba91`. All three cases used the same directory, arguments, daemon
and output redirection. The read and wait targeted a completed mock turn.

| JSON command | 0.2.0 executable | 0.2.1 executable | 0.2.1 Zsh function |
| --- | ---: | ---: | ---: |
| `--version` | 1,985 | 1,828 | 84 |
| `ls` | 2,030 | 1,916 | 112 |
| `read REF` | 2,041 | 1,905 | 117 |
| `wait REF` | 2,017 | 1,980 | 101 |

```sh
# Optionally set PAI_BASELINE to a compatible older binary for the first column.
python3 tests/bench.py result/bin/pai --shell
```

The gain comes from skipping process creation. These timings exclude loading
the integration, starting a new shell, command substitution, daemon startup
and actual agent execution. A program spawning the executable on each call
still pays process startup costs. In a separate single x86-64 Linux run,
`ls` took 347 µs via the executable and 66 µs via the function.

## Using another harness

`pai ls --harnesses` shows known names and base argument vectors. Add
`--installed` to show only programs found on PATH. This works offline, starts
no daemon and executes none of the listed programs. `installed` only checks the
launch executable. Check that it's the expected program, particularly for short
names such as Vercel's `fx`. Adapters may require a separate CLI, environment
settings and a provider login. Actual capabilities are negotiated on connection.

### Choosing a driver

```sh
pai new codex --driver native
pai new claude --driver acp
pai --json ls --harnesses --installed
```

| Shortcut | Direct interface | ACP adapter |
| --- | --- | --- |
| `codex` | [`codex app-server`](https://developers.openai.com/codex/app-server/) | `codex-acp` |
| `claude` | [Claude Code](https://code.claude.com/docs/en/cli-reference) bidirectional stream JSON | `claude-agent-acp` |
| `pi` | `pi --mode rpc` with prompt dispositions and `agent_settled` | `pi-acp` |

For a short name with both installed, Pai preserves the existing ACP setup.
With only the native CLI installed, it launches the direct driver. Use
`--driver native` or `--driver acp` to pin the choice for new work. An explicit
adapter alias such as `codex-acp` always selects ACP. No driver retries through
another. Existing sessions retain the original executable, arguments and driver.
Discovery returns `driver`, `native_installed`, `acp_installed`, `native_argv`
and `acp_argv`. The selected driver is `codex`, `claude`, `pi` or `acp`.

Direct drivers manage launch flags, cancellation, configuration, tool events
and session IDs. Use `--model` and `--effort` with exact identifiers. Pi model
IDs include the provider, e.g. `provider/model`. Codex reports models and effort
choices from App Server. Claude reports applied settings and commands. Pi
reports available models, the current thinking level and commands. The Codex
driver exposes no slash commands. Use `--commands` to check each connection.

Native `usage` events expose the input and output token counts the harness
reports. The scope is `thread` for cumulative Codex snapshots, `turn` for Claude
and `message` for Pi. Counts have different cache semantics and can be missing.
Do not sum cumulative snapshots or use them for billing.

Other harnesses use their own ACP command or a separate adapter.

| Shortcut | Local command |
| --- | --- |
| `pai new agy` | `agy acp` or `antigravity acp` |
| `pai new grok` | [Grok Build](https://docs.grok.com/build/cli/headless-scripting#acp) via `grok agent stdio` |
| `pai new fx` | `fx acp` from [Vercel FX](https://github.com/vercel-labs/fx) |
| `pai new opencode` | `opencode acp` |
| `pai new copilot` | `copilot --acp --stdio` |
| `pai new kiro` | `kiro-cli acp` |
| `pai new muse` | `muse acp` from Muse Code |

For new sessions, [Google directs Gemini CLI users to Antigravity](https://geminicli.com/)
and [Cursor is now Grok Build](https://forum.cursor.com/t/cursor-is-now-grok-build/179623).
Discovery marks `gemini` and `cursor` as legacy. The JSON `successor` field names
`agy` and `grok` respectively and is empty for other entries. These are suggestions.
Pai keeps each original launch command and never switches a session to a different harness.

The [built-in list](../src/harnesses.odin) contains 48 harness presets. It recognizes
all 46 [ACP registry](https://agentclientprotocol.com/get-started/registry) IDs
checked on 2026-12-28. Kimi and OpenCode each have two IDs for one command.
FX, Hermes, OpenClaw and OpenHands are additional entries. The list ships in
the executable. It never fetches remote updates. Extra ACP launch flags go after `--`,
for example `pai new fx -- --ask`. For a temporary Nix environment with the
Codex and Pi adapters, run `nix shell nixpkgs#codex-acp nixpkgs#pi-acp`.
The Claude adapter is available as `nixpkgs#claude-agent-acp` where unfree
packages are allowed.

**Any ACP v1 or v2 stdio server can be tried immediately.** Run
`pai new -- my-agent serve --acp` with the command documented by its author.
There is no need to register it or modify Pai. Custom entries must speak ACP over stdio.

For a reusable name, add an entry to `~/.pai/harnesses.json` (or
`$PAI_HOME/harnesses.json`). Create the directory with mode 0700 if needed.

```json
{
  "my-agent": ["my-agent", "serve", "--acp"],
  "review": ["/opt/tools/reviewer", "acp", "--profile", "code review"]
}
```

Use `pai new review` immediately. Each element is one literal argument.
Use a PATH command or an absolute executable path. Pai does no shell expansion.
Names use lowercase letters, digits, underscores and hyphens, cannot start with
a hyphen and cannot replace built-ins. Use a regular file owned by you, at most
64 KiB and writable only by you. Symlinks, including Home Manager links, are rejected. Pai ignores project-local registrations.
New sessions save their resolved command for recovery. Editing a shortcut
doesn't change an existing session. Never put secrets in launch arguments.

## Model and effort

Use the harness's defaults or request exact native values. Antigravity 1.6.4
exposes Gemini Neon (High) as two selectors.

```sh
worker=$(pai new agy --model gemini-4-neon --effort high)
pai --json read "$worker" --config
```

To discover values, open a session without flags and inspect it.

```sh
pai --json read "$worker" --capabilities
pai --json read "$worker" --config
```

Capabilities describe this connection. `live` reports availability, `driver` the
persisted integration and `protocol` the ACP version (0 if unknown, null for direct drivers). Check `model_selection`,
`effort_selection`, `commands`, `cancel`, `resume` and `steer` before relying on a feature.
`supported` means Pai has a route for that operation. `unsupported` means it has
none with the current settings. `unknown` means there is no current evidence,
for instance after disconnection. Command discovery can also be `pending`.
The `resume` value survives disconnection and describes protocol support.
A harness can still discard an empty session. Check `permissions`, `usage_events` and `fork` separately.
Ordinary prompts always use the FIFO queue. Explicit native controls are separate.

| Operation | Where available | How to verify |
| --- | --- | --- |
| `pai send ID:TURN --steer TEXT` | Native Codex, after turn acknowledgement | Check `.steer` and the matching event. |
| `pai send ID --key KEY --compact` | Idle native Codex and Pi | Check `.compact`. Wait on the returned reference. |
| `pai read ID --context` | Codex token updates, Pi session statistics and ACP usage updates | Inspect `.context.tokens`, `.context.window` and sample `.turn` / `.at`. |
| `pai send ID --answer TICKET 2,1` | Native single-choice questions | Check `.question_mode` and inspect the operator ticket. |

Steering takes up to 4 KiB of plain text. Pai passes the acknowledged native
turn ID as `expectedTurnId`. It refuses stale references, compaction turns and
turns awaiting a ticket or previous steering acknowledgement. The receipt
`steer_requested` identifies the request by `seq`. A later `steered`,
`steer_failed` or `steer_uncertain` event carries that sequence in `detail`.
A missing acknowledgement is also uncertain. Never replay it blindly.
Pi's steering command cannot bind to an expected turn ID, so Pai leaves it disabled.

Compaction is a distinct `kind=compact` turn. It can incur provider cost and
discard context. Pai waits for native completion and omits the generated summary
from its result. Compaction turns cannot seed context packets. `--context`
returns the last reported estimate. The sample can lag completion. A null
sample or token count means unavailable. Pai never infers remaining space
from cumulative billing totals.

`--config` shows the last reported settings and advertised values for the
[ACP configuration selectors](https://agentclientprotocol.com/protocol/v1/session-config-options)
`model` and `thought_level`. Pai recognizes the effort selectors `reasoning_effort`,
`reasoning-effort`, `thinking_level` and `effort`. An explicit category takes
precedence over the selector ID. For v1 agents without a modern model selector
it also understands `models.availableModels` and `session/set_model`. Check each
option's `method`. Legacy success acknowledges the requested model without
necessarily returning a fresh list. The JSON responses to `new`, `send --resume` and
ordinary `read` include `model` and `effort`. Empty fields mean unknown. The values
describe the adapter's latest report. A combined option list above 64 KiB is omitted.

For ACP, Pai sets the model first because the effort choices may change. It checks the
ACP response after each change. If an explicit choice is unsupported, ambiguous
or unconfirmed, setup fails before any prompt is sent. Requested values are
rechecked on native reload. Later native settings updates refresh the reported
values. Pai never changes the permission mode. Adapters without selectors can
still run with their normal defaults or documented native flags after `--`.

## Sessions and turns

Run commands from the **same physical working directory**. Pai uses the whole path as
the workspace, including for discovery, parent links, senders and context imports.
Subdirectories and other worktrees have separate views. A session ID identifies one
mailbox. A reference such as `ec2be681300d4a45:7` selects one turn in it.

| Command | Result |
| --- | --- |
| `pai new [--group LABEL] [--name ALIAS] [--objective TEXT] [--key KEY] [--parent ID] NAME [--model ID] [--effort LEVEL] [-- ARGS...]` | Wait for initialization and session creation, then print the Pai ID. |
| `pai send ID [--key KEY] TEXT` | Persist one turn and print its reference. Use `-` to read stdin or `-- TEXT` for a flag-like argument. |
| `pai wait REF... [--result] [--timeout SECONDS]` | Block on up to 64 turns. Return the first completion or blocker. A bare ID selects the latest turn at registration. Add `--result` to fetch the answer in the same call. |
| `pai wait REF... [--ready or --all] [--brief]` | Collect a page of receipts or bounded answers. Check each outcome. |
| `pai read REF... --progress` | Inspect one turn or up to 64 targets in a single call. |
| `pai read REF [--limit N]` | Read one exact turn or the latest 1–20 turns for a session, newest first. Default 1. |
| `pai stop REF` | Withdraw a queued turn or request cancellation of an active one. A bare ID targets active work. Wait to confirm. |
| `pai ls [--group LABEL]` | Discover sessions, status, parents and queue sizes in this directory. |
| `pai ls --checkpoint` | Recover a bounded work list and an event cursor. |

Put `--json` before the command for one JSON object on stdout, including failures.
Use `.id` from new, `.ref` from send, `.status` and `.reason` from wait,
`.turns[0].result` from read and `.sessions[]` from ls. SQLite fields including
`can_load` (0 or 1), sequence numbers and session queue counts are strings.
Health and cleanup counters are JSON numbers. ACP payloads preserve
their JSON types. The local socket protocol is internal.

**Upgrading to 0.5.** The IPC version changed. Reload any Zsh integration
after restarting the daemon. Existing sessions retain their recorded drivers.
The 0.2 release changed the JSON error field from a string to an object.
Finish active turns and release adapters before replacing an older daemon
(see the daemon replacement instructions below). A newer CLI refuses to
execute requests through an older daemon. Startup migrates existing SQLite history
and receipts in place. Old tool summaries keep their text without invented fields.

```json
{"schema_version":1,"error":{"code":"session_not_found","message":"unknown session in this directory","retryable":false}}
```

Branch on [`error.code`](../src/errors.odin). When available, `rpc_code` preserves
the native numeric error. `wait_timeout`, `commands_pending`, `queue_full` and
`worker_limit` mark the same Pai operation safe to repeat after the condition changes. A failed turn keeps its cause in both `wait` and
`.turns[].error` on `read`. A successful history read can contain failed turns.
`delivery_uncertain` requires checking for side effects. `auth_required`,
`quota_exceeded`, `rate_limited`, `model_unsupported` and `native_session_missing`
are distinct. Unknown adapter errors stay generic. Pai never classifies an
agent's text as a provider error.

| Exit | Meaning |
| --- | --- |
| 0 | Operation succeeded. For send this is acceptance. A turn wait means `done`. Command and event waits return a snapshot or page. Verify the actual work. |
| 1 | Runtime, adapter, capability or IPC error. Inspect state if delivery is ambiguous. |
| 2 | Invalid invocation or conflicting retry key. |
| 3 | Unknown or inapplicable target in this workspace. |
| 4 | Wait timed out. The work continues. |
| 5 | Failed, cancelled, incomplete or uncertain turn, or a blocked offline queue. |
| 6 | An operator must inspect a permission or question ticket. |

### Collaborate

```sh
lead=$(pai new --name lead-42 codex)
worker=$(pai new --name lint-42 --parent "$lead" --objective 'CLI validation' pi)
ref=$(pai send @lint-42 --key check-1 'Review CLI validation. No edits. Cite tests.')
pai ls --children @lead-42
pai --json wait "$ref" --result --timeout 120
```

`@name` works wherever you use a session ID, including `@name:TURN`.
Names are case-sensitive, durable and unique per directory. Use 1–64
ASCII letters, digits, dots, underscores or hyphens. A standalone
`--objective` is a discoverable label of up to 1,024 bytes. `--prompt` or `--from`
submits a task during creation. Keep secrets out of labels.

`ls --children` and `ls --siblings` default to the calling `PAI_SESSION`.
Supply the reference session explicitly from an outside shell. A managed
agent must create children under itself. Pai returns `wait_cycle` when
a managed turn wait would leave the group with no independent way to finish.
For example, if A waits for B or C and B waits for A, C cannot also wait
solely for A. Return a partial result or wait for an independent worker.
Use timeouts on external dependencies and event subscriptions.

Use `pai --json ls --children @lead-42 --summary` for counts only.
`total` counts sessions and `queued` counts all waiting turns. `status`
groups sessions by current state, including permission and question blockers.
`latest` groups their newest turns by status, with `none` for no turns.
A queued follow-up can hide an active turn in `latest`. Missing counts are
zero. The same flag works with `--siblings` or the entire current directory.
Use exact receipts to verify individual outcomes.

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

For a durable signal without a model turn, use
`pai send ID --key notice-42 --notify 'Tests passed. See report.txt'`. A
notification is a session event, even while offline. Observe it with
`wait ID --after SEQ` or `read ID --events`. Look for `kind=notification`, `detail`
(up to 4 KiB) and `data.sender`. It never starts a harness or injects text
into its context. Notification keys are separate from turn keys.

`pai read ID --events` returns up to 50 summaries, newest first. Use a turn
reference to narrow the view. Each event has a stable `type`, a specific
`kind`, a `seq` and structured `data`. Session and turn events track lifecycle.
Tool updates are patches keyed by `toolCallId`. Missing fields are unchanged.
Progress reports plan counts, permission reports tickets and completion reports
the final status and reason. Pai omits thought content, plan text, tool arguments
and diffs from history.

`pai read ID --commands` returns the latest
[advertised commands](https://agentclientprotocol.com/protocol/v1/slash-commands).
V1 agents may advertise commands later. When `availability` is `pending`,
use `pai wait ID --commands --timeout 5`. V2 setup replaces any earlier
list, even when the response omits commands.
An explicit empty list returns `unsupported`. A timeout leaves discovery open.
Send e.g. `pai send "$worker" '/compact'` only
if listed. Pai checks again at dispatch and forwards unmodified prompt text.
A leading path like `/tmp/src/main.odin` is ordinary text. After reload, a queued
command at the FIFO head waits up to three seconds for the first advertisement.
If none arrives, Pai takes the session offline and retains the queue. Inspect
the queue before resuming or withdrawing a command. An explicit list that no
longer contains the command fails that turn and lets the next one run.

### Follow a group without polling

```sh
pai --json wait @lead-42 --children --event completed --after 0 --timeout 60
pai --json wait --project --event blocked --after 0 --timeout 60
pai --json wait @lint-42 --event message.received --after 0 --timeout 60
```

Use `--children` for direct children, including any added while you wait,
or `--project` for this exact directory. A managed caller can omit its own
ID with `--children`. A page has 1–50 events in increasing sequence order.
Start at zero, process each `.events[]` once by `.seq` and save `.cursor`
only after processing the page. Keep separate cursors per scope and filter.
On timeout, disconnection or restart reuse the previous cursor. Explicitly
pruned turn events are no longer available. An event receipt is historical.
Use the original `ID:TURN` to check the current outcome or approval request.

`completed` matches all terminal turn states, including failures. `blocked`
matches permission and question requests. Omit `--event` to receive both,
plus the other events. Match results to assigned receipts by `.id` and
`.turn`. `children.settled` belongs to the parent and is also included in
its child stream. It means the direct child queues drained at that instant.
Check outcomes and artifacts before declaring success.

### Local callbacks

Observers installed into harnesses are independent of Pai callbacks. An
operator can subscribe a trusted executable to future events in one directory.

```sh
pai hook add turn.completed ./verify.sh --timeout 20
pai hook add session.failed ./notify.sh
pai --json hook ls
pai hook remove 1
```

Use exact topics for registrations. Event waits also accept these names.

| Scope | Topics |
| --- | --- |
| Session | `session.created`, `session.ready`, `session.resumed`, `session.closed`, `session.failed` |
| Turn | `turn.queued`, `turn.started`, `turn.completed`, `turn.cancelled`, `turn.failed`, `turn.incomplete`, `turn.uncertain` |
| Coordination | `permission.requested`, `question.requested`, `message.received`, `children.settled` |
| External observations | `native.started`, `native.stopped`, `native.compacted`, `native.ended` |

A successful turn produces `turn.completed`. `message.received` is a
notification. Hooks receive one line of JSON on stdin with `schema_version`,
`seq`, `event`, `id`, `turn`, `at` and, for a turn, `ref`. No model text is
included. For example, a local script can extract the reference and run
`pai --json read "$ref"`. Standard output and error go to the null device.
Write any report to a chosen file.

- Registration pins the file digest. Use an executable of up to 1 MiB without
  shared write access. No shell expansion or project auto-discovery occurs.
  Remove and register again after editing. The executable runs as your OS
  user in the registered directory. Review its dependencies too.
- The environment contains `PAI_HOME`, `PAI_HOOK`, `PAI_EVENT_SEQ` and a
  minimal PATH with Pai, `/usr/bin` and `/bin`. Use absolute paths for
  other tools. Pai permits only read, wait and list operations in callbacks
  to prevent accidental recursion. This is a cooperative guard.
- Up to 64 registrations share four asynchronous process slots, one run
  per registration at a time. The default timeout is 10 seconds, configurable
  from 1 to 300. With no registrations the daemon installs no event trigger
  and runs no hook timer.
- SQLite queues metadata with the event. The daemon commits an attempt
  before starting a script. Exit failures and timeouts advance the queue.
  A daemon crash can leave a script executing. An interrupted attempt is
  marked `uncertain` and pauses that registration. Check `state`, `pending`,
  `seq`, `last_failure` and `failure_seq`. Reconcile effects and inspect the
  retained events before removing and re-registering. Removal discards any
  pending backlog. A running hook must finish or time out first.

### Permissions and recovery

`operator_once` routes supported ACP approvals, individual Codex command and
file-change requests, and individual Claude tool requests to a human. The
operator sees the native details under `.request.native` for direct drivers.
Pai refuses persistent grants, plan mode transitions and unsupported dialogs.
This controls requests the harness sends. It cannot intercept tools that the
harness already permits. Pi RPC reports `native_policy`. Pi can run tools without
a Pai ticket. Only untimed select dialogs are routed. Only use it in an environment
with appropriate native permissions.

On exit 6 branch on `.status`. For `question`, only the operator gets
`.questions` and `.request`. Each question has numbered choices. For example,
`pai send ID --answer TICKET 2,1` selects the second option for question one
and the first for question two. Supported requests include Codex
`item/tool/requestUserInput`, Claude `AskUserQuestion` and Pi `select`.
Pai accepts up to eight questions with up to 16 distinct labels each.
Secret, multi-select, free-text and timed Pi requests are declined. Questions
and answers stay out of Pai's event history. The model may repeat them.
A question cannot approve a tool or be answered through `--select`.

For `permission` inspect `.permission.title`, `.permission.choices`, `.ticket` and `.ref`.
The request can belong to an earlier turn blocking your queue. The operator's
wait also includes the raw live `.request` for inspecting scope. Agent callers
with `PAI_SESSION` get the bounded choices. A withdrawn ticket becomes invalid.
An operator can use `pai send ID --select TICKET OPTION_ID` with an offered
`allow_once` or `reject_once` ID. Wait again. Pai rejects persistent grants and
calls carrying a Pai sender. Use `pai stop REF` to cancel the blocking turn when
there is no acceptable option. Cancellation declines outstanding requests. An unconfirmed cancellation after five seconds becomes uncertain.

`pai stop ID --close` releases an idle adapter. The history remains. After a daemon
restart or release, inspect `pai ls` and `pai read ID --events`. Use
`pai send ID --resume` to explicitly [load the same native ID](https://agentclientprotocol.com/protocol/v1/session-setup)
and release queued turns. Pai rechecks native support at initialization.
V1 requires `loadSession`. V2 requires session capability and a confirmed idle
snapshot on `session/resume`. Pai ignores replayed output and refuses to replace
the session if loading fails. Keep adapters without resume support live for follow-ups.
On release, Pai closes the adapter's input, allows one second to save and
exit, then sends SIGTERM and waits another half second before SIGKILL. Reaping
runs asynchronously. `--close` waits for the adapter to exit. SIGTERM to the
daemon also releases workers and marks interrupted work uncertain.

Pai commits the running state **before** writing a prompt. A crash in that window,
lost transport or malformed reply can leave a turn `uncertain`. Inspect files and
native state before continuing. Pai never automatically resubmits that turn.
For retryable submissions, give each intended turn a stable key of 1–128 bytes.
Retry with the same session, sender, key and message to recover the original
reference, even offline. This deduplicates submissions. It cannot guarantee
exactly-once behavior inside an external tool.

Use `pai new --key KEY ...` for creation, especially with `--from`. Keys
are scoped to the physical workspace and sender. The recorded request covers
the driver, resolved argv, parent, model, effort, source and handoff fields.
Environment variables are excluded. A replay returns the same ID, current
status and original handoff reference. It cannot relaunch a worker or enqueue
another copy. A changed request returns `key_conflict`. Use a fresh key for
a deliberate new attempt, including after setup failure.

`pai ls` and session reads include `active_ref` and `queued`. A large backlog
cannot hide the running turn. `pai read ID --queue` returns the first 256
queued `refs` in order with a `truncated` marker. Exact turn selectors,
including `read ID:TURN --events`, return `turn_not_found` for missing turns.

For an intentional follow-up, `pai send ID --key KEY --wake TEXT` queues
normally on a live worker. It can reopen a cleanly released, resumable
worker whose latest turn succeeded and whose queue is empty. Check
`read ID --capabilities` for `wake` of `live`, `eligible` or `unavailable`.
An eligible worker can still fail native reload. Acceptance gives you a
receipt before any result. Wait for that exact turn. After a crash inspect
history and use explicit resume. Use `--notify` for an inference-free signal.

### Limits and cleanup

`pai ls --health` reports daemon-wide live and closing worker counts,
queued turns, effective limits and their validity. Worker records and
`dormant_here` are scoped to this workspace. Each record includes executable
availability, whether setup succeeded, the last turn and last observed error.
Codex account discovery requests no token refresh. `account_present` means
an account was reported, without validating its credentials. Other values
are `required`, `not_required` and `unknown`. Use `ls --harnesses --installed`
to discover programs before opening any session.

These defaults can be overridden in `$PAI_HOME/limits.json` (normally
`~/.pai/limits.json`). The daemon reads the file at startup.

```json
{"workers":128,"queue":256,"total_queue":4096,"idle_seconds":600,"max_depth":8,"descendants":512}
```

Limits count live or closing harness processes, queued turns per mailbox and
queued turns across the daemon. Dormant sessions take no worker slot. The
daemon checks retry keys before capacity and preserves accepted work. A full
queue permits immediate dispatch on an idle session. An invalid file blocks
new admissions until corrected and restarted. Workers must be 1–4096, queue
limits 1–604800 and idle time 0–604800 seconds. Zero disables idle release.
With a positive timeout only resumable workers whose latest turn is `done`
are released after an idle interval. Use `send ID --wake` or `send ID --resume`
to restore one.

`max_depth` limits generations below the root (1–64). `descendants`
limits total child creations anywhere under that root (1–604800). A closed
or failed child still counts. A retry with its original key uses no extra
slot. These budgets survive restart. Reuse workers for follow-ups.

To retain the newest 20 settled turns, an operator can close a worker and
run `pai stop ID --prune 20`. This irreversibly clears older prompt and
result bodies, failure details and turn events, up to 64 turns per call.
If a reader still needs a result in the batch, Pai returns `session_busy`
and deletes nothing. Retry after the reader finishes or disconnects.
Repeat while `more` is true. Queued and uncertain work, session events,
IDs, outcomes and retry receipts survive. Keyed turns retain a prompt digest
for conflict detection. A pruned body has `pruned=true` and `wait --result`
returns `history_pruned`. SQLite reuses freed pages. File size may stay the
same. This does not erase native harness history.

### Branch a Codex thread

`pai new codex --fork ID` asks native Codex to copy the **whole thread** into an
independent session in the same workspace. It submits no prompt. Use only for
an intentional full-history branch. The original must use the same Codex
executable, support persistence, have no active work and have completed its
latest turn successfully. Pai checks the returned origin and new thread ID.
`fork_id` records the source Pai session. Its Pai mailbox history stays separate.
Use `--from` for a bounded handoff across harnesses.

### Hand off a selected result

```sh
pai read "$turn" --packet --objective 'Check the finding' --artifacts 'src/store.odin'
pai --json new --key "check-$turn" --from "$turn" --objective 'Check the finding' --artifacts 'src/store.odin' opencode
```

`--from` requires an explicit completed turn and already submits the first prompt.
Pass `.ref` from the JSON creation response to `pai wait REF --result`.
If the destination cannot start, its handoff turn fails with the setup error.
The packet includes source reference, workspace, up to 1 KiB of request and 4 KiB
of answer, a truncation flag, and optional `--objective`, `--decisions`,
`--artifacts` and `--open` text. The encoded packet must fit 12 KiB. Paths remain
references. No files are copied or opened. If only a subset should travel, pipe
a reviewed summary to `pai send ID -`. No hidden reasoning or provider state is exported.

## Operating boundaries

- Pai uses a Unix socket, an exclusive file lock and SQLite WAL with full synchronous
  commits under `~/.pai`. Override with an absolute `PAI_HOME`. The directory must
  be private to its owner (0700). Keep it on local storage. All projects normally share
  one daemon. Use [`--host`](#run-a-worker-on-another-machine) or run the CLI in
  the target workspace through Rex. Pai opens no TCP port.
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
- Text only. Prompts are limited to 64 KiB of UTF-8, harness frames to 4 MiB and the
  accumulated assistant text to 1 MiB. A v2 turn accepts up to 256 assistant
  message IDs. Setup buffers at most 64 metadata updates totaling 256 KiB.
  A session read clips each prompt to 12 KiB
  and answer to 64 KiB with an ellipsis. Inspect `prompt_truncated`,
  `result_truncated` or `truncated`. Read a specific turn for its full stored
  exchange. Text is finalized at turn completion. Tool summaries are available earlier.
  Idle resumable workers expire after 10 minutes by default (`idle_seconds: 600`;
  set `0` in `limits.json` to disable). To replace the daemon, finish work and close
  adapters, verify the PID recorded in `daemon.lock`, then terminate that daemon.
  The next CLI call starts the new binary.
