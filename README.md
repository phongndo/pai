# Pai 派

Give a coding agent a task, close your terminal, and come back for the result.
Pai keeps a mailbox for each session so you can run several agents at once,
send follow-ups and hand work from one harness to another.

[![CI](https://github.com/phongndo/pai/actions/workflows/ci.yml/badge.svg)](https://github.com/phongndo/pai/actions/workflows/ci.yml)
[Releases](https://github.com/phongndo/pai/releases) · [Guide](docs/guide.md) · [Harness support](docs/support.md) · [Agent skill](skills/pai/SKILL.md)

## Install

On macOS or Linux, arm64 or x86-64, choose one method.

```sh
brew install phongndo/tap/pai
```

```sh
curl -fsSL https://github.com/phongndo/pai/releases/latest/download/install.sh | sh
```

The script verifies the archive checksum, installs into `~/.local/bin` and
offers optional agent setup on a terminal. Add that directory to your PATH.
Set `PAI_NO_SETUP=1` to skip the picker or `PAI_INSTALL_DIR` to change the destination.

<details>
<summary>mise, Nix, npm and manual downloads</summary>

```sh
mise use -g github:phongndo/pai@0.8.0
nix profile add github:phongndo/pai#pai-bin
npm install -g https://github.com/phongndo/pai/releases/latest/download/pai.tgz
```

Try without installing globally with `nix run github:phongndo/pai#pai-bin -- --help` or
`npx -y --package=https://github.com/phongndo/pai/releases/latest/download/pai.tgz pai --help`.
The version pin lets mise find a new release during its default waiting period.
The npm tarball includes the four native executables and selects one locally.

For NixOS, nix-darwin or Home Manager, add the flake as an input and use its
overlay to get the pinned binary as `pkgs.pai`. The default flake package
and `pkgs.pai-source` build from source.

```nix
inputs.pai.url = "github:phongndo/pai";
# In your system configuration
nixpkgs.overlays = [ inputs.pai.overlays.default ];
```

For a manual install, download the [archive](https://github.com/phongndo/pai/releases/latest)
matching your machine and check it against `SHA256SUMS`. Extract `pai` into a
directory on PATH. With a signed-in GitHub CLI you can verify its provenance
with `gh attestation verify ARCHIVE --repo phongndo/pai`.

</details>

## Try it

Sign in to a supported harness using its own CLI. Run these commands in a
project you trust. Substitute an installed harness for `codex` if needed.

```sh
pai ls --harnesses --installed
worker=$(pai new codex)
turn=$(pai send "$worker" 'Review the current changes. No edits. Cite files and lines.')
pai wait "$turn" --result --timeout 120
```

A timeout leaves the work running. Keep the turn reference in `$turn` or find
the session with `pai ls`. In the same directory you can read the result,
continue the conversation or release the worker.

```sh
pai read "$turn"
followup=$(pai send "$worker" 'Which finding should I fix first?')
pai wait "$followup" --result
pai stop "$worker" --close
```

Run `pai install` to choose harnesses or `pai install --all` for detected
harnesses and Zsh. Restart the harness and ask it to use Pai. Use
`pai install skill` for instructions only or `pai install zsh` for
[faster shell calls](docs/guide.md#faster-calls-from-zsh). `pai uninstall`
removes selected integrations.

## How it works

One local daemon starts on demand. Pai stores sessions, turns and events in
SQLite and talks to Codex, Claude Code and Pi through native drivers, or to
other programs over [ACP](https://agentclientprotocol.com). Each harness keeps
its own login, tools and context. Pai itself is a single Odin binary.

| Command | Purpose |
| --- | --- |
| `new` | Open a session or hand off a selected result |
| `send` | Queue a turn, follow up or notify a peer |
| `wait` | Block until a turn finishes or needs input |
| `read` | Inspect a result, queue, capabilities or context packet |
| `stop` | Cancel work or release a process |
| `ls` | Discover workers, harnesses and status |

For parallel work, keep the returned turn references and collect a bounded
answer from each worker in one call.

```sh
a=$(pai new codex --async --group review --prompt 'Review tests. No edits.')
b=$(pai new agy --async --group review --prompt 'Review error handling. No edits.')
pai --json wait "$a" "$b" --all --brief --timeout 180
pai --json ls --group review --checkpoint
```

Check the status of each item. Use `wait REF --result` for the full answer.
See [collection and recovery](docs/guide.md#collect-a-batch), including opt-in
parent delivery, and [JSONL](docs/guide.md#batch-local-commands) for scripts.
Different sessions run in
parallel. Within one session Pai delivers turns in order. If a crash leaves
delivery uncertain, check for side effects before sending more work.

**Use trusted agents and projects.** Sessions are scoped to the physical
working directory. Programs running as your OS user share its permissions.
Prompts and replies persist locally in plaintext under `~/.pai`.
Review [permissions and recovery](docs/guide.md#permissions-and-recovery)
before unattended use.

## Learn more

- [Programmatic use](docs/guide.md#call-pai-from-a-program) and [JSON schema](src/response.schema.json)
- [Parallel agents](docs/guide.md#collaborate), [handoffs](docs/guide.md#hand-off-a-selected-result) and [remote work](docs/guide.md#run-a-worker-on-another-machine)
- [Build and test without a provider](docs/development.md), [state machines](STATE-MACHINES.md) and [benchmarks](docs/benchmarks.md)

Developer preview · [MIT](LICENSE)
