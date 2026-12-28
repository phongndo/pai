# Pai 派

Pai gives a native coding agent a durable local address, a FIFO mailbox and a history
of turns. It's a single Odin executable. The first caller starts a per-user daemon.
Pai talks directly to Codex App Server, Claude Code and Pi, and negotiates
[ACP v1](https://agentclientprotocol.com/protocol/v1/transports) or the
[ACP v2 preview](https://agentclientprotocol.com/protocol/v2/migration) over stdio.
Scripts and other agents use the same six CLI commands.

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

Run `pai install` for the picker, or name the harnesses. Each selected
target gets the skill and, where supported, a passive lifecycle observer.
Use `pai install skill` to install only the skill. Setup runs locally without
starting the daemon, downloading packages, logging in or granting native trust.

```sh
pai --json install --list
pai install --all --dry-run
pai install codex claude pi
pai install --all
pai uninstall claude
pai uninstall --all
```

`install integrations` is an alias. Both installers accept names, numbers or
`--all`. The latter selects detected native CLIs on PATH. `uninstall --all`
also checks paths for harnesses you have removed. Shared skill installation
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
checksum-marked copies of its [skill](skills/pai/SKILL.md) and Pi extension.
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
[JSON Schema](src/response.schema.json) without starting the daemon. Each JSON
reply includes `schema_version` (currently `1`). Accept extra properties within
a version. Nix checks validate the integration suite against the same schema.

```python
import json
import subprocess

def pai(*args, text=None):
    p = subprocess.run(["pai", "--json", *args], text=True, input=text,
                       capture_output=True)
    return p.returncode, json.loads(p.stdout)

code, worker = pai("new", "codex", "--key", "reviewer-42", "--driver", "native")
if code:
    raise SystemExit(worker["error"]["code"])
code, receipt = pai("send", worker["id"], "--key", "review-42", "-",
                    text="Review src/store.odin. No edits. Cite lines.")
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

For progress, call `pai --json wait ID --after 0 --timeout 60`. It returns 1–50
events in ascending sequence order and the last sequence as `.cursor`. Supply
that cursor to the next `--after` on the same mailbox. An empty page blocks.
Timeout leaves your cursor unchanged. To start at the current end, use the
newest `.events[0].seq` from `read ID --events`. A page can include other turns.
An event wait returns 0 on delivery, even for a failed turn. Use a turn wait for
the outcome and any live operator ticket.

## Faster calls from Zsh

With the matching Pai executable on PATH, load the integration once in an existing Zsh.

```zsh
eval "$(pai --shell zsh)"
pai --json ls
```

The [shell function](src/pai.zsh) opens the local Unix socket directly.
The daemon runs the same Odin argument parser, workspace checks and output
formatter. Each invocation owns its connection. A blocked wait leaves other
connections free. No helper process stays running. The function requires the
Zsh socket, stat and system modules. It never edits shell configuration.

The first call can still launch the executable to start the daemon. So do
`new`, `send --resume`, stdin sends, harness discovery and calls with long
socket paths. After writing to the socket, a lost response never triggers a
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

The [built-in list](src/harnesses.odin) contains 48 harness presets. It recognizes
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
| `pai read ID --context` | Codex token updates and Pi session statistics | Inspect `.context.tokens`, `.context.window` and sample `.turn` / `.at`. |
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
| `pai new [--name ALIAS] [--objective TEXT] [--key KEY] [--parent ID] NAME [--model ID] [--effort LEVEL] [-- ARGS...]` | Wait for initialization and session creation, then print the Pai ID. |
| `pai send ID [--key KEY] TEXT` | Persist one turn and print its reference. Use `-` to read stdin or `-- TEXT` for a flag-like argument. |
| `pai wait REF... [--result] [--timeout SECONDS]` | Block on up to 64 turns. Return the first completion or blocker. A bare ID selects the latest turn at registration. Add `--result` to fetch the answer in the same call. |
| `pai read REF [--limit N]` | Read one exact turn or the latest 1–20 turns for a session, newest first. Default 1. |
| `pai stop REF` | Withdraw a queued turn or request cancellation of an active one. A bare ID targets active work. Wait to confirm. |
| `pai ls` | Discover sessions, status, parents and queue sizes in this directory. |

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

Branch on [`error.code`](src/errors.odin). When available, `rpc_code` preserves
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
`--objective` is a discoverable label of up to 1,024 bytes. Only `--from`
submits a task during creation. Keep secrets out of labels.

`ls --children` and `ls --siblings` default to the calling `PAI_SESSION`.
Supply the reference session explicitly from an outside shell. A managed
agent must create children under itself. Pai returns `wait_cycle` when
a managed turn wait would leave the group with no independent way to finish.
For example, if A waits for B or C and B waits for A, C cannot also wait
solely for A. Return a partial result or wait for an independent worker.
Use timeouts on external dependencies and event subscriptions.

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
{"workers":128,"queue":256,"total_queue":4096,"idle_seconds":0,"max_depth":8,"descendants":512}
```

Limits count live or closing harness processes, queued turns per mailbox and
queued turns across the daemon. Dormant sessions take no worker slot. The
daemon checks retry keys before capacity and preserves accepted work. A full
queue permits immediate dispatch on an idle session. An invalid file blocks
new admissions until corrected and restarted. Workers must be 1–4096, queue
limits 1–604800 and idle time 0–604800 seconds. Zero disables idle release.
With a positive timeout only resumable workers that have completed a turn
are released after an idle interval. Use `send ID --resume` to restore one.

`max_depth` limits generations below the root (1–64). `descendants`
limits total child creations anywhere under that root (1–604800). A closed
or failed child still counts. A retry with its original key uses no extra
slot. These budgets survive restart. Reuse workers for follow-ups.

To retain the newest 20 settled turns, an operator can close a worker and
run `pai stop ID --prune 20`. This irreversibly clears older prompt and
result bodies, failure details and turn events, up to 64 turns per call.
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
  Idle expiry is disabled by default. To replace the daemon, finish work and close
  adapters, verify the PID recorded in `daemon.lock`, then terminate that daemon.
  The next CLI call starts the new binary.

## Runtime invariants

The [state machine map](STATE-MACHINES.md) traces each transition, its
owner, what survives a restart and how to handle an ambiguous result.
It includes the [wait-any deadlock example](STATE-MACHINES.md#how-wait-any-avoids-deadlock)
and the [different completion signals](STATE-MACHINES.md#inside-one-live-worker)
used by each driver.

- [`main.odin`](src/main.odin) selects the CLI or daemon. The daemon owns one
  poll loop and one SQLite writer. The socket queues connections during
  recovery. Request processing begins after the recovery transaction commits.
- Every driver uses the same [FIFO dispatcher](src/acp.odin). SQLite allows
  one active turn per mailbox. Dispatch commits before writing a prompt.
  A stalled worker holds its own mailbox. A closed session has no process
  or poll slot.
- [ACP v2 insertion](https://agentclientprotocol.com/protocol/v2/prompt-lifecycle)
  acknowledges delivery. Pai checks message identity and waits for foreground
  activity to end. An initial idle snapshot cannot complete a turn. Pai
  implements a text-session subset and declines unrelated foreground work,
  detached tasks and full transcript replay.
- The [store](src/store.odin) rejects illegal turn transitions, out-of-order
  callback claims and attempts to run an uncertain callback again.

The loop uses nonblocking sockets, independent pipes for adapter input and output,
bounded accept batches, reusable poll storage and cached statements with their
bindings cleared after each query. Each poll
batch uses temporary memory. Long-lived data owns its buffers. An event can
wake [waiters](src/mailbox.odin) for its session without querying unrelated
mailboxes. Polling still scans connected descriptors. Worker and queue limits bound admission.
Memory, available file descriptors and storage also limit concurrency. SQLite commits share one writer. Adjacent tool
notifications from the same 16 KiB read share a transaction. A turn response or
permission request ends the batch before the corresponding state transition.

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
macOS binaries under Rosetta. Linux ARM64 was type-checked and the flake evaluated
for all four systems. Native Linux ARM64 execution remains unverified.

### Live checks on macOS

**0.5.1** fixed an issue found by running Antigravity 1.6.4 with real
[workspace hooks](https://antigravity.google/docs/hooks/?tab=cli) and the
[skill](https://antigravity.google/docs/skills?tab=cli). The test installed
into a temporary home and placed the generated files unchanged in a temporary
workspace's `.agents` directory. Using the existing native login, `/pai` read
the skill example and ran `pai --json ls --external`. The event feed recorded
`native.started` then `native.stopped` for one external identity. The user
config directory is covered by fixtures. A clean home without a login could
only verify installation and removal.

Claude Code 2.1.337 and Pi 1.12.0 emitted real SessionStart events in temporary
homes. Codex CLI 0.180.0 recognized four user hooks through `hooks/list` and
reported them as untrusted. Trust was left unchanged. Grok, Copilot and FX
observers have configuration and payload fixture coverage only. The installed
FX 0.0.21 did not advertise hook management. Managed sessions use their
drivers directly and need no observer.

**0.5.0** opened the three native drivers and reproduced the empty
session reload limitation. Two concurrent Antigravity repository reviews
ran through ACP, each with one dispatch and one ordered `turn.completed`
callback. Retrying a key returned the same receipt. Notifications did not
start additional turns. The session IDs survived release and reload.

**0.4.0** opened Codex, Claude Code and Pi on Apple Silicon. Each rejected a
reload of an empty session. With a temporary local endpoint returning
deterministic model responses, all three installed CLIs completed two
prompts and resumed the same ID. Codex acknowledged a steer. Codex and Pi
both reported context usage and completed manual compaction. Pi rejected
compaction of a too-small session. Structured questions were tested with
protocol fixtures. These checks used no paid provider prompts.

**Direct drivers in 0.3.0** were checked on Apple Silicon. Codex CLI 0.180.0
completed a real prompt, a same-ID resume and a recall test. A separate
native fork recalled its parent’s marker and resumed as the child. Claude
Code 2.1.337 and Pi 1.12.0 opened, advertised commands and resumed. Claude
required login and Pi failed to refresh its configured provider session.
Both real executables also discovered the installed skill and passed prompt,
usage, resume and history checks against a temporary loopback test endpoint
with deterministic responses. These were separate from live provider checks.

The following results cover earlier ACP checks.

| Harness | Observed |
| --- | --- |
| Antigravity 1.6.4, Vercel FX 0.0.21, GitHub Copilot CLI 1.0.118 (v1), codex-acp 2.9.0 (v2) | Prompt, same-ID reload and marker recall passed. Of these four only Antigravity reloaded a fresh empty session. |
| claude-agent-acp 0.114.0 (v2), OpenCode 2.6.7 (v1) | Created sessions, advertised commands and reloaded after a prompt. The prompt itself required authentication. |
| pi-acp 0.0.35 with Pi 1.8.0 (v1) | Created a session, advertised commands and reloaded. The answer failed exact marker verification. |
| Grok Build 1.0.104, Muse Code 1.4.28, Kiro 3.8.0, Qwen Code 0.28.7 | Authentication required before a session could be created. |
| Earlier v1 checks only | pi-acp 0.0.36 with Pi 1.12.0 and Kilo 7.8.32 needed login for prompts. Cline 3.0.77, Gemini CLI and Cursor CLI required authentication during session creation. |
| Goose 1.60.2 (earlier v1 check) | Initialized, then returned ACP error -32603 during session creation. |
| Mistral Vibe 3.1.5 (earlier v1 check) | Session startup timed out after 60 seconds. |
| Other shortcuts | No live validation yet. |

A separate ACP check reproduced the empty-session limitation outside Pai.
FX and Copilot both exited cleanly on EOF, then rejected the original empty
ID with session not found (FX -32602, Copilot -32002). Keep a fresh session
live until its first real task. Pai never submits a dummy prompt or silently
creates a replacement.

Pai 0.2 was checked against 11 local harnesses, including adapters made
available on a temporary PATH. Seven opened and four passed the prompt and
recall checks. Always inspect the actual result. The opt-in conformance script
checks negotiated capabilities, configuration, discovery and advertised resume.
With prompts it also checks receipt deduplication, wait, event and result
agreement, and native recall. It emits one JSON record per harness, omitting
agent output and provider diagnostics. It runs in temporary workspaces
and state directories with normal native settings. It closes each adapter and
tests reload when advertised. Native history may remain. The examples using `--prompt`
send up to two potentially billable prompts per harness and verify the answer.

```sh
python3 tests/live.py --installed result/bin/pai
python3 tests/live.py --driver native --prompt result/bin/pai codex claude pi
python3 tests/live.py result/bin/pai claude agy fx pi
python3 tests/live.py --prompt result/bin/pai claude agy fx pi
python3 tests/live.py --prompt --model gemini-4-neon --effort high result/bin/pai agy
```

Antigravity 1.6.4 confirmed `gemini-4-neon` with `high` effort and advertised
27 commands after the first prompt. An immediate read on a fresh session
returned zero commands. The same native ID and settings survived
release and reload, and the second turn recalled the random marker. The full
repository review took 8 min 56 s. A five-minute wait expired while the turn
continued. Tool events resumed after a long quiet interval. Wait on the original
turn until it completes or reports a blocker, then inspect its result.

### Pai 0.5.1 measurements

Three runs per binary of `tests/bench.py --scale` on an Apple M4 Max,
using local mock ACP workers and no registered callbacks. Each timing is
the median of the three run medians. The baseline was `83f80219`.

| Metric | 0.5.0 | 0.5.1 |
| --- | ---: | ---: |
| Executable bytes | 782,512 | 799,040 |
| Idle daemon RSS, KiB | 4,144 | 4,176 |
| Fresh executable `ls`, µs | 2,468 | 2,265 |
| Socket `ls`, µs | 51 | 49 |
| Socket send + wait + read, µs | 371 | 346 |
| With 512 unrelated blocked waits, µs | 653 | 647 |
| With 16 stalled workers, µs | 316 | 325 |
| With those workers offline, µs | 326 | 316 |

These runs measure ordinary caller latency. Cycle detection runs only
when a managed turn would block on another turn. The 512-wait case
measures the cost of scanning existing clients. Run-to-run variation
overlaps for most timings.

The 0.5.1 crash test recovered 100 blocked mock workers and verified all
100 queued turns without duplicate dispatch in 0.96 s on Apple Silicon
and 1.23 s on x86-64 Linux. Those times include reload and verification.
The interrupted turns remained `uncertain`.

### Pai 0.5 measurements

These are single runs on the same Apple M4 Max against the 0.4 package
from `704162b8`. Each used the corresponding IPC version. Commands used
a warm daemon, no registered callbacks and deterministic mock ACP workers.
The shell comparison measured 101 invocations in an existing Zsh.

| Metric | 0.4 | 0.5 |
| --- | ---: | ---: |
| Executable bytes | 715,936 | 782,512 |
| Idle daemon RSS, KiB | 3,920 | 4,144 |
| Fresh executable `ls`, median µs | 1,980 | 1,953 |
| Loaded Zsh `ls`, median µs | 119 | 116 |
| Socket `ls`, median µs | 44 | 48 |
| Socket send + wait + read, median µs | 353 | 325 |
| Same with 512 unrelated waits, median µs | 678 | 648 |
| Same with 16 stalled workers, median µs | 348 | 307 |
| Same with those workers offline, median µs | 326 | 304 |
| 800 reads of 768 KiB, seconds | 8.21 | 8.18 |
| RSS after the readers and workers closed, KiB | 52,224 | 16,352 |

The large-read test uses eight concurrent clients and checks every answer.
A growing virtual arena returns excess scratch pages at the end of each
poll batch. Large reply buffers and turn answers have individual lifetimes.
Retained RSS fell by 69% in this workload. Startup and idle memory still
matter. These measurements do not establish a speedup for every operation.
On x86-64 Linux the 0.5 static binary was 2,885,904 bytes, idle RSS was
3,312 KiB and post-burst RSS was 6,944 KiB.

The 0.5 scale test also checks a coordinator collecting exactly 100 unique
completed child references in two cursor pages after the crash. Opening and
queueing took 0.42 s on macOS and 1.25 s on Linux. Recovery and verification
took 0.99 s and 1.21 s respectively. These times exclude actual model work.

### Pai 0.4 measurements

On 2026-12-28, `python3 tests/scale.py result/bin/pai` started 100 mock
ACP processes, blocked a turn on each, and queued a second keyed message
per mailbox. The test killed the daemon, checked the interrupted turns
were uncertain, explicitly resumed every native ID, and checked exactly
two dispatches per mailbox. No interrupted prompt was resubmitted.

| Host | Open and queue | Crash, resume and verify |
| --- | ---: | ---: |
| Apple Silicon macOS | 0.43 s | 1.00 s |
| x86-64 Linux | 1.28 s | 1.16 s |

One Apple M4 Max comparison with `tests/bench.py --shell` used the package
from `86a618b4` and Pai 0.4. Timings are medians in a running Zsh.

| Metric | 0.3 | 0.4 |
| --- | ---: | ---: |
| Executable bytes | 649,792 | 715,936 |
| Idle daemon RSS (KiB) | 3,760 | 3,936 |
| Fresh executable `ls` (µs) | 1,878 | 1,987 |
| Loaded function `ls` (µs) | 115 | 122 |
| Local socket `ls` (µs) | 45 | 49 |

With `--scale` the 0.4 median socket send, wait and read took 0.311 ms.
It took 0.379 ms with 128 unrelated blocked waits and 0.619 ms with 512.
The separate stalled-worker test measured 0.294 ms with 16 live, blocked
workers and 0.289 ms with those mailboxes offline. The poll loop still scans
connected clients. All measurements exclude provider latency.

### Pai 0.3 measurements

One Apple M4 Max run of `python3 tests/bench.py result/bin/pai --shell` measured
a 649,792-byte executable, 3,648 KiB idle daemon RSS and 45 µs median empty
socket list. A fresh `pai ls` took 1.874 ms median from Zsh versus 113 µs
through the loaded function. These measurements exclude native workers and
model time.

### Pai 0.2 measurements

Four alternating pairs on Apple M4 Max compared `2bde8a0f` with `ea1d1fda`
(AB, BA, AB, BA). Both used the same v1 echo worker, accepting either
initial version offer, and the corresponding private socket verb prefix.
These are medians across runs of `python3 tests/bench.py result/bin/pai --scale` with local SQLite
and no provider latency.

| Metric | 0.1 | 0.2 |
| --- | ---: | ---: |
| Executable bytes | 500,720 | 550,336 |
| Idle daemon RSS (KiB) | 3,416 | 3,616 |
| CLI startup (ms) | 2.142 | 2.039 |
| Cold list and DB creation (ms) | 8.934 | 9.061 |
| Empty socket list (µs) | 46 | 46 |
| Socket send, wait, read (ms) | 0.278 | 0.282 |
| Same turn with 512 unrelated waiters (ms) | 0.605 | 0.605 |
| CLI send, wait, read (ms) | 7.165 | 7.141 |
| 4,001 tool updates (ms) | 13.058 | 16.545 |
| Concurrent socket read during updates, p95 (ms) | 0.522 | 0.655 |
| Warm daemon RSS after bursts (KiB) | 7,512 | 9,352 |

The new runtime records structured updates and uses more memory after
bursts. Each benchmark run used five bursts. The Apple Silicon package
closure measured 544.1 KiB. The static x86-64 Linux executable measured
2,620,512 bytes. Its Nix closure also includes build-time references to
glibc and libgcc.

### Earlier tool-heavy workloads

On Apple M4 Max, four paired runs of `python3 tests/bench.py PATH_TO_PAI --scale` compared the
package from `bf0a65d3` with the hardened runtime in `9454da41`. Each run sent five bursts
of 4,001 tool notifications while another session served reads. The table
reports the median across runs of each metric, in AB, BA, AB, BA order.

| Measurement | Before | After |
| --- | ---: | ---: |
| Burst completion, median | 164.71 ms | 13.13 ms |
| Other session socket read, p95 during burst | 5.450 ms | 0.513 ms |
| CLI startup, median | 2.175 ms | 2.068 ms |
| Socket send, wait and read, median | 0.282 ms | 0.279 ms |
| Same turn with 512 unrelated waits | 0.586 ms | 0.601 ms |
| Executable | 484,208 bytes | 500,720 bytes |
| Idle daemon RSS | 3,304 KiB | 3,392 KiB |

The measurements include independent adapter pipes and model negotiation support.
The benchmark uses a mock adapter and excludes provider latency. One independent
x86-64 Linux run of the new static package measured 2,568,160 bytes, 2,680 KiB
idle RSS, 146 ms per burst and 5.69 ms p95 for concurrent socket reads. The
subsequent filename-only packaging change brought the Linux executable to
2,564,064 bytes and left the Apple Silicon executable at 500,720 bytes.

### Earlier size and latency comparison

Measured on 2026-12-28 using the packaged binary from `a258f220` and optimized
build `ab4375a6` on an Apple M4 Max and an x86-64 Linux host. The table shows the median
of four per-build medians in alternating pairs (AB, BA, AB, BA). Both binaries
used the then-current `python3 tests/bench.py PATH_TO_PAI --scale`, a fresh private
database per run, the same deterministic ACP worker and full SQLite sync.
The Linux machine had slower durable writes. Compare columns within one host.

| Measurement | macOS before | macOS after | Linux before | Linux after |
| --- | ---: | ---: | ---: | ---: |
| Executable bytes | 2,527,280 | 484,208 | 3,963,720 | 2,550,368 |
| Idle daemon RSS (KiB) | 4,248 | 3,288 | 3,700 | 2,714 |
| CLI startup (ms) | 2.138 | 1.952 | 0.283 | 0.269 |
| Cold `ls` with DB creation (ms) | 6.610 | 7.052 | 21.860 | 18.697 |
| Warm CLI `ls` (ms) | 2.201 | 1.973 | 0.275 | 0.270 |
| Empty socket `ls` (µs) | 52 | 42 | 16 | 22 |
| Read oldest turn by ID (µs) | 65 | 43 | 67 | 18.5 |
| CLI turn (ms) | 7.201 | 6.494 | 8.089 | 5.502 |
| Socket turn (ms) | 0.368 | 0.273 | 7.341 | 5.011 |
| Socket turn with 32 unrelated waits (ms) | 0.595 | 0.289 | 7.607 | 5.038 |
| With 128 waits (ms) | 1.378 | 0.324 | 8.387 | 5.022 |
| With 512 waits (ms) | 4.721 | 0.582 | 11.431 | 5.061 |
| With 16 stalled workers (ms) | 0.316 | 0.294 | 7.429 | 5.000 |
| With those 16 workers offline (ms) | 0.304 | 0.244 | 7.390 | 5.028 |

Each turn includes send, wait, read and a checked reply. Timing includes process
launch for CLI calls, socket connection and JSON handling for RPCs. Each run has
100 samples per timed row, 40 for CLI turns and one cold start. RSS measures the
daemon alone after startup and list calls. The scale test needs over 512 file
descriptors. The measurements exclude model latency. Cold macOS startup and
empty Linux socket lists got slower. macOS now shares SQLite with the OS, so
the file size savings include code supplied by the system.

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
