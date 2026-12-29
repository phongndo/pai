# Harness support

Pai 0.7.0 has three native drivers and 48 launch presets. Use
`pai ls --harnesses --installed` to find executables. This checks PATH only.
For a live session use `pai --json read ID --capabilities` to see what the
harness actually offers. Authentication stays in the harness.

| Harness | Route | Evidence so far |
| --- | --- | --- |
| Codex | Native App Server | Live prompt, resume, recall and fork |
| Claude Code, Pi | Native | Installed CLIs with deterministic model endpoint, resume and history |
| Antigravity | ACP | Live parallel reviews, recall, model selection and workspace hooks |
| FX, Copilot, codex-acp | ACP | Live prompt, resume and recall |
| OpenCode, claude-agent-acp | ACP | Session setup and discovery, blocked at provider login |
| pi-acp | ACP | Opened, but recall did not match |
| Grok Build, Muse, Kiro, Qwen | ACP | Login needed before session creation |
| Other presets and custom ACP commands | ACP | Check individually, see version-specific results below |

These results span several Pai versions. CI uses deterministic local processes.
No one needs a provider account to run it. See the [driver guide](guide.md#choosing-a-driver)
for differences in permissions, context and control.

## Platforms

Release CI builds, tests and checks the installer on macOS and Linux for
both arm64 and x86-64. The binaries use system SQLite on macOS and static
SQLite on Linux. The remote transport has local protocol tests with a
stand-in SSH command. Rex runs the ordinary CLI on the target machine.

### Live checks on macOS

**Source build, 2026-12-28.** Antigravity 1.6.4 completed 16 scoped reviews
with `gemini-helium` at `medium` effort. For the first 12, turn receipts,
completion events and callbacks matched one for one. Four further reviews
used `new --async` on a single JSONL stream. All four sessions confirmed
both settings and reported context occupancy. No billable token totals
were available from these runs.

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
uv run --locked python tests/live.py --installed result/bin/pai
uv run --locked python tests/live.py --driver native --prompt result/bin/pai codex claude pi
uv run --locked python tests/live.py result/bin/pai claude agy fx pi
uv run --locked python tests/live.py --prompt result/bin/pai claude agy fx pi
uv run --locked python tests/live.py --prompt --model gemini-4-neon --effort high result/bin/pai agy
```

Antigravity 1.6.4 confirmed `gemini-4-neon` with `high` effort and advertised
27 commands after the first prompt. An immediate read on a fresh session
returned zero commands. The same native ID and settings survived
release and reload, and the second turn recalled the random marker. The full
repository review took 8 min 56 s. A five-minute wait expired while the turn
continued. Tool events resumed after a long quiet interval. Wait on the original
turn until it completes or reports a blocker, then inspect its result.
