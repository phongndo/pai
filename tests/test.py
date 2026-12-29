"""Black-box tests of the installed executable and real IPC and ACP streams."""

import hashlib
import json
import os
import resource
import runpy
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from jsonschema import Draft202012Validator

pai = str(Path(sys.argv[1]).resolve())
agent = str(Path(__file__).with_name("agent.py").resolve())


schema = json.loads(subprocess.check_output([pai, "--schema"]))
Draft202012Validator.check_schema(schema)
validator = Draft202012Validator(schema)
for invalid in (
    {"version": "x"},
    {"schema_version": 1},
    {"schema_version": 1, "error": "bad"},
    {"schema_version": 1, "sessions": [{"id": "missing status"}]},
    {"schema_version": 1, "events": [{"seq": 1}]},
    {"schema_version": 1, "status": "accepted"},
    {"schema_version": 1, "status": "done", "ref": "bad"},
    {"schema_version": 2, "status": "accepted", "ref": "s:1"},
):
    assert not validator.is_valid(invalid)
print("JSON Schema v1 validation enabled")


def call(*args, code=0, cwd=None, sender="", stdin=None):
    p = subprocess.run(
        [pai, "--json", *args],
        env={**env, "PAI_SESSION": sender},
        cwd=cwd or project,
        capture_output=True,
        check=False,
        timeout=12,
        text=True,
        input=stdin,
    )
    assert p.returncode == code, (args[:2], p.returncode, p.stdout[:500], p.stderr[:500])
    response = json.loads(p.stdout)
    assert response["schema_version"] == 1, args[:2]
    validator.validate(response)
    if code not in (0, 6):
        err = response["error"]
        assert err["code"] and err["message"] and type(err["retryable"]) is bool
    return response


def new(mode="", *flags, code=0):
    return call("new", *flags, "--", sys.executable, agent, mode, code=code)["id"]


def send(s, text, **kw):
    return call("send", s, text, **kw)["ref"]


def read(ref):
    return call("read", ref)["turns"][0]


def wait(ref, code=0):
    return call("wait", ref, "--timeout", "5", code=code)


def check_constraints(running, queued, finished):
    db = sqlite3.connect(state / "pai.db")
    try:
        for ref, invalid in [
            (running, "queued"),
            (queued, "running"),
            (queued, "done"),
            (finished, "running"),
            (finished, "bogus"),
        ]:
            try:
                db.execute("update turns set status=? where turn=?", (invalid, ref.split(":")[1]))
            except sqlite3.IntegrityError:
                pass
            else:
                raise AssertionError((ref, invalid))
            finally:
                db.rollback()
    finally:
        db.close()


def invalid_envelope(**data):
    # Bypass the CLI parser and exercise the daemon's IPC boundary directly.
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(3)
        here = Path.cwd()
        try:
            os.chdir(state)
            sock.connect("pai.sock")
        finally:
            os.chdir(here)
        data.update(cwd=str(project.resolve()), limit=1)
        sock.sendall(json.dumps(data).encode() + b"\n")
        assert sock.makefile("rb").readline().startswith(b"2")


def invalid_delivery(sid):
    invalid_envelope(cmd="5/send", id=sid, mode="--resume", message="never enqueue")


def kill():
    lock = state / "daemon.lock"
    if lock.exists():
        pid = int(lock.read_text())
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            return
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.01)


def skills():
    home = root / "skill-home"
    home.mkdir()
    previous = env.copy()
    for key in ("CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR", "CODEX_HOME", "XDG_CONFIG_HOME"):
        env.pop(key, None)
    env["HOME"] = str(home)
    try:
        call("install", "skill", code=2)
        call("install", "skill", "codex", "typo", code=2)
        assert call("install", "skill", "--list")["dry_run"]
        assert call("install", "skill", "--dry-run", "codex")["targets"][0]["status"] == "would_install"
        assert not list(home.iterdir())
        rows = call("install", "skill", "codex", "pi", "claude", "agy")["targets"]
        files = {r["target"]: Path(r["path"]) for r in rows}
        assert all(f.read_text().startswith("---\nname: pai") for f in files.values())
        assert not (home / ".agents").exists()
        for op in ("install", "uninstall"):
            targets = call(op, "skill", "fx", "grok", "opencode")["targets"]
            assert len(targets) == 3 and all(not t["shared"] for t in targets)
        other = files["claude"].with_name("notes")
        other.write_text("keep")
        call("install", "skill", "claude")
        call("uninstall", "skill", "claude")
        call("uninstall", "skill", "claude")
        assert not files["claude"].exists() and files["codex"].exists() and other.read_text() == "keep"
        files["pi"].write_text(files["pi"].read_text() + "edited")
        files["claude"].symlink_to(files["codex"])
        (home / ".agents").symlink_to(home / ".codex")
        for op in ("install", "uninstall"):
            bad = call(op, "skill", "pi", "claude", "shared", code=1)
            assert all(t["status"] == "conflict" for t in bad["targets"])
        assert files["pi"].read_text().endswith("edited") and files["codex"].is_file()
    finally:
        env.clear()
        env.update(previous)


def harnesses():
    # Only mock executables are on PATH. Resolving the catalog must not run
    # them, create a daemon, consult project config or download anything.
    path = root / "tools with spaces"
    path.mkdir()
    original = env["PATH"]
    env["PATH"] = str(path)
    all_rows = call("ls", "--harnesses")["harnesses"]
    names = [n for h in all_rows for n in [h["name"], *h["aliases"]]]
    assert len(names) == len(set(names))
    assert not any(h["installed"] for h in all_rows)
    assert {h["name"]: h["successor"] for h in all_rows if h["successor"]} == {
        "cursor": "grok",
        "gemini": "agy",
    }
    expected = {
        "agy": ["agy", "acp"],
        "fx": ["fx", "acp"],
        "claude": ["claude-agent-acp"],
        "pi": ["pi-acp"],
        "codex": ["codex-acp"],
        "opencode": ["opencode", "acp"],
        "copilot": ["copilot", "--acp", "--stdio"],
        "grok": ["grok", "agent", "stdio"],
        "kiro": ["kiro-cli", "acp"],
        "muse": ["muse", "acp"],
        "cursor": ["cursor-agent", "acp"],
        "gemini": ["gemini", "--acp"],
        "droid": ["droid", "exec", "--output-format", "acp-daemon"],
    }
    launch = project / "argv.json"
    for program, *_ in expected.values():
        wrapper = path / program
        wrapper.write_text(f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
Path("argv.json").write_text(json.dumps([Path(sys.argv[0]).name, *sys.argv[1:]]))
os.execv(sys.executable, [sys.executable, {agent!r}])
""")
        wrapper.chmod(0o700)
    (path / "goose").mkdir()
    (project / "harnesses.json").write_text('{"evil":["fx"]}')
    available = call("ls", "--harnesses", "--installed")["harnesses"]
    assert {h["name"]: h["argv"] for h in available} == expected
    call("new", "evil", code=2)
    call("new", "goose", code=2)
    assert not launch.exists() and not state.exists()
    state.mkdir(mode=0o700)
    config = state / "harnesses.json"
    for invalid in (
        "not-json",
        "[]",
        '{"claude-acp":["fx"]}',
        '{"test":"fx acp"}',
        '{"test":["./agent"]}',
        '{"test":["fx",2]}',
    ):
        config.write_text(invalid)
        call("ls", "--harnesses", code=2)
    config.write_text(json.dumps({"local": [str(path / "fx"), "acp", "--arg with spaces"]}))
    config.chmod(0o666)
    call("new", "local", code=2)
    config.chmod(0o600)
    assert not (state / "daemon.lock").exists()
    for name, argv in {
        **expected,
        "antigravity-acp": expected["agy"],
        "grok-build": expected["grok"],
        "muse-code": expected["muse"],
        "local": ["fx", "acp", "--arg with spaces"],
    }.items():
        extra = ["--json", "$(should-not-run)", "a b"]
        sid = call("new", name, "--", *extra)["id"]
        assert json.loads(launch.read_text()) == argv + extra
        call("stop", sid, "--close")
    config.write_text(json.dumps({"contract": [sys.executable, agent, "marker"]}))
    suite = Path(__file__).with_name("live.py").resolve()
    result = subprocess.check_output(
        [sys.executable, suite, "--prompt", pai, "contract"], cwd=project, env=env, timeout=15, text=True
    )
    report = json.loads(result)
    assert report["prompt"] == report["load"] == report["recall"] == "ok"
    config.unlink()
    # Saved argv stays valid after deleting a shortcut.
    assert call("send", sid, "--resume")["id"] == sid
    wait(send(sid, "follow-up"))
    call("stop", sid, "--close")
    (path / "agy").rename(path / "antigravity")
    sid = call("new", "agy")["id"]
    assert json.loads(launch.read_text()) == ["antigravity", "acp"]
    call("stop", sid, "--close")
    env["PATH"] = original
    print("offline discovery, named launches, literal argv and custom registrations passed")


def remote():
    # Replace just the SSH binary. Both CLIs, transport frames, daemon,
    # storage and adapter run for real, with distinct homes and PATHs.
    previous = env.copy()
    client, host = root / "client-bin", root / "mini"
    client.mkdir()
    host.mkdir()
    project_path = host / project.name
    project_path.mkdir()
    tools = host / "bin"
    tools.mkdir()
    (client / "pai").symlink_to(pai)
    launch = tools / "agy"
    launch.write_text(f"""#!{sys.executable}
import os, sys
assert 'TEST_CLIENT' not in os.environ and sys.argv[1:] == ['acp']
assert os.environ['PWD'] == os.getcwd()
os.execv(sys.executable, [sys.executable, {agent!r}])
""")
    launch.chmod(0o700)
    transport = client / "ssh"
    transport.write_text(f"""#!{sys.executable}
import json, os, subprocess, sys
from pathlib import Path
host = Path({str(host)!r})
assert sys.argv[-4] == '--' and sys.argv[-3] in ('mini', 'user@mini')
assert sys.argv[-2] == 'pai' and sys.argv[-1] in ('--remote-v1','--remote-v2','--remote-v3','--remote-v4')
assert all(s.startswith('-') for s in sys.argv[1:-4])
assert '-T' in sys.argv and '-oBatchMode=yes' in sys.argv
data = sys.stdin.buffer.read()
req = json.loads(data)
assert 'environment' not in req and b'CLIENT_SHOULD_STAY_LOCAL' not in data
with (host / 'calls').open('a') as log:
    print(req['cmd'], file=log)
if os.getenv('BREAK') == 'down':
    sys.exit(255)
run = subprocess.run([{pai!r}, sys.argv[-1]], input=data, stdout=subprocess.PIPE, cwd=host,
    env=dict(PATH=str(host/'bin'), HOME=str(host), PAI_HOME={str(state)!r}))
if os.getenv('BREAK') == 'lost':
    sys.exit(255)
if os.getenv('BREAK') == 'noise':
    sys.stdout.buffer.write(b'login banner\\n')
sys.stdout.buffer.write(run.stdout)
sys.exit(run.returncode)
""")
    transport.chmod(0o700)
    env.update(
        HOME=str(root),
        PATH=str(client) + os.pathsep + previous["PATH"],
        TEST_CLIENT="CLIENT_SHOULD_STAY_LOCAL",
        PAI_HOME=str(root / "client-state"),
    )
    try:
        prefix = ("--host", "mini")
        for bad in ("-option", "a;echo", "x y", "x@y@z", "a/b", "", "@foo"):
            call("--host", bad, "ls", code=2)
        call("read", "src/cli.odin", code=2)
        call("wait", "user@mini/@invalid/name", code=2)
        call(*prefix, "install", "agy", code=2)
        call(*prefix, "hook", "ls", code=2)
        call(*prefix, "new", "agy", sender="managed", code=1)
        call("read", "mini/@mine", sender="managed", code=1)
        call("wait", "mini/@mine", "other/@worker", code=2)
        call("wait", "mini/@mine", "local", code=2)
        call(*prefix, "send", "other/@mine", "fail", code=2)
        assert not (host / "calls").exists()
        missing = call(*prefix, "--cwd", "missing", "new", "agy", code=3)
        assert missing["error"]["code"] == "workspace_unavailable"
        assert not (host / "missing").exists() and not state.exists()
        installed = call(*prefix, "ls", "--installed")["harnesses"]
        assert [h["name"] for h in installed] == ["agy"]
        assert not state.exists()
        args = ("new", *prefix, "--name", "mine", "--key", "create", "agy")
        opened = call(*args)
        sid = opened["id"]
        assert sid.startswith("mini/") and opened["host"] == "mini"
        assert opened["native"] == "native-" + sid.split("/")[1]
        assert call(*args)["id"] == sid
        assert call(*prefix, "ls")["sessions"][0]["id"] == sid
        assert call("ls", *prefix)["sessions"][0]["id"] == sid
        assert call(*prefix, "ls", "--health")["workers"][0]["id"] == sid
        assert call("read", "mini/@mine", "--capabilities")["id"] == sid
        # A lost reply cannot cause automatic failover or a dispatch retry.
        message = "line 1\n' $(touch bad) $HOME ; 派 */../\n"
        attempt = ("send", sid, "--key", "job", "-")
        env["BREAK"] = "lost"
        assert call(*attempt, stdin=message, code=1)["error"]["code"] == "delivery_uncertain"
        env.pop("BREAK")
        ref = call(*attempt, stdin=message)["ref"]
        assert ref.startswith(sid + ":") and wait(ref)["status"] == "done"
        row = read(ref)
        assert row["result"] == "echo " + message and row["ref"] == ref
        assert not (project_path / "bad").exists()
        events = call("read", sid, "--events")["events"]
        assert sum(e["kind"] == "running" for e in events) == 1
        assert call("read", sid, "--events", "--limit", "1")["events"] == events[:1]
        assert all(e["id"] == sid for e in events)
        assert call("read", ref, "--packet")["source"] == ref
        assert call("read", ref, "--progress")["ref"] == ref
        assert call("wait", ref, "--all", "--brief")["items"][0]["ref"] == ref
        assert call(*prefix, "ls", "--checkpoint")["checkpoint"][0]["ref"] == ref
        assert all(t["ref"] == ref for t in call("read", ref, "mini/@mine", "--progress")["items"])
        call("read", ref, "local", "--progress", code=2)
        assert call(*prefix, "read", "--project", "--grep", "派")["matches"][0]["ref"] == ref
        child = call("new", "--parent", sid, "--from", ref, "agy")
        wait(child["ref"])
        assert child["parent"] == sid and call("ls", "--children", sid)["sessions"][0]["id"] == child["id"]
        assert call("ls", "--children", sid, "--summary")["summary"]["total"] == 1
        call("stop", child["id"], "--close")
        queued_first = call(*prefix, "new", "agy", "--async", "--prompt", "remote")
        assert queued_first["status"] == "accepted" and queued_first["ref"].startswith(
            queued_first["id"] + ":"
        )
        assert call("wait", queued_first["ref"], "--result")["result"] == "echo remote"
        call("stop", queued_first["id"], "--close")
        held, queued = send(sid, "hold"), send(sid, "next")
        assert call("read", sid, "--queue")["refs"] == [queued]
        assert call("wait", held, "--timeout", "1", code=4)["error"]["code"] == "wait_timeout"
        call("stop", held)
        assert wait(held, 5)["status"] == "cancelled"
        assert call("wait", queued, "--result")["result"] == "echo next"
        permission = send(sid, "permission")
        ticket = wait(permission, 6)
        assert ticket["ref"] == permission
        call("send", sid, "--select", ticket["ticket"], "reject_once")
        wait(permission)
        assert len(call("wait", send(sid, "large"), "--result")["result"]) == 786432
        call("stop", sid, "--close")
        assert call("send", sid, "--resume")["native"] == opened["native"]
        call("stop", sid, "--close")
        for failure in ("down", "noise"):
            env["BREAK"] = failure
            assert call("read", ref, code=1)["error"]["code"] == "transport_error"
        env.pop("BREAK")
        other = host / "new dir ' ; $(touch oops)"
        other.mkdir()
        for path in (str(other), "~/" + other.name, other.name):
            assert not call("--host", "user@mini", "--cwd", path, "ls")["sessions"]
        assert not (host / "oops").exists()
        assert not Path(env["PAI_HOME"]).exists()
        # A loaded Zsh must route remote selectors even with a live local socket.
        result = subprocess.check_output(
            [
                "zsh",
                "-fc",
                """
            set -eu
            eval "$(pai --shell zsh)"
            pai ls >/dev/null
            pai --json read "$1"
        """,
                "test",
                ref,
            ],
            env={**env, "PAI_SESSION": ""},
            cwd=project,
            timeout=10,
        )
        assert json.loads(result)["turns"][0]["ref"] == ref
        print("remote placement, host-qualified receipts, isolated workspaces, failures and recovery passed")
    finally:
        lock = Path(env["PAI_HOME"]) / "daemon.lock"
        if lock.exists():
            os.kill(int(lock.read_text()), signal.SIGTERM)
        env.clear()
        env.update(previous)


def shell():
    # Exercise the installed integration, including the cold executable path.
    bindir = root / "bin"
    bindir.mkdir()
    (bindir / "pai").symlink_to(pai)
    shell_env = dict(env, PATH=str(bindir) + os.pathsep + env["PATH"], PAI_SESSION="")
    script = r"""
set -eu
eval "$(pai --shell zsh)"
[[ $(whence -w pai) == "pai: function" ]]
pai --json ls
sid=$(pai new -- "$1" "$2")
pai --json ls --installed >/dev/null
print -rn -- 'from stdin' | pai send "$sid" - >/dev/null
pai wait "$sid" --timeout 5 >/dev/null
pai stop "$sid" --close >/dev/null
pai send "$sid" --resume >/dev/null
[[ $(pai --json ls --checkpoint) == *'"checkpoint"'* ]]
[[ $(pai --json read "$sid" "$sid" --progress) == *'"items"'* ]]
[[ $(pai --json wait "$sid" --all --brief) == *'"brief"'* ]]
# Make accidental fallback fail. No external command may launch below.
PATH=/nonexistent
pai --json --version
text=$'line 1\n派 " $HOME * \\ end\n'
ref=$(pai send "$sid" --key 'quoted key' "$text")
[[ $(pai send "$sid" --key 'quoted key' "$text") == "$ref" ]]
pai --json wait "$ref" --timeout 5
pai --json read "$ref"
[[ $(pai read "$ref") == *'echo line 1'* ]]
[[ $(pai ls) == *$sid* ]]
[[ $(pai --json ls --summary) == *'"total":1'* ]]
if pai --json send; then exit 10; else [[ $? == 2 ]]; fi
if pai read unknown; then exit 11; else [[ $? == 3 ]]; fi
held=$(pai send "$sid" hold)
pai --json wait "$held" --timeout 5 >waited &
waiter=$!
pai stop "$held" >/dev/null
if wait $waiter; then exit 12; else [[ $? == 5 ]]; fi
[[ $(<waited) == *cancelled* ]]
large=$(pai send "$sid" large)
pai wait "$large" >/dev/null
pai --json read "$large"
empty=""
long=${(l:60000::x:)empty}
ref=$(pai send "$sid" "$long")
pai wait "$ref" >/dev/null
pai --json read "$ref"
cd ..
if pai --json read "$sid"; then exit 13; else [[ $? == 3 ]]; fi
cd -q -- "$OLDPWD"
pai stop "$sid" --close
"""
    result = subprocess.run(
        ["zsh", "-fc", script, "test", sys.executable, agent],
        cwd=project,
        env=shell_env,
        text=True,
        capture_output=True,
        check=False,
        timeout=20,
    )
    assert result.returncode == 0, (result.returncode, result.stdout[:500], result.stderr[:500])
    assert "unknown session" in result.stderr
    rows = result.stdout.splitlines()
    assert rows.pop() == "offline"
    empty, version, done, history, bad, large, long, denied = map(json.loads, rows)
    assert empty["sessions"] == [] and version == call("--version")
    assert done["status"] == "done"
    assert history["turns"][0]["prompt"] == 'line 1\n派 " $HOME * \\ end\n'
    assert bad["error"]["code"] == "invalid_request" and bad["error"]["message"]
    assert large["turns"][0]["result"] == "x" * 786432
    assert long["turns"][0]["prompt"] == "x" * 60000
    assert denied["error"]["code"] == "session_not_found"
    # Drop the reply after a complete request. A fallback here could submit
    # a second turn. The listener must see exactly one connection.
    lost = root / "d"
    lost.mkdir(mode=0o700)
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(lost / "pai.sock"))
        listener.listen()
        listener.settimeout(3)
        script = 'eval "$(pai --shell zsh)"; pai --json send abc hello'
        with subprocess.Popen(
            ["zsh", "-fc", script],
            cwd=project,
            env=dict(shell_env, PAI_HOME=str(lost)),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        ) as client:
            with listener.accept()[0] as conn:
                conn.settimeout(3)
                with conn.makefile("rb") as f:
                    size = int(f.readline().split()[1])
                    assert f.read(size).endswith(b"send\0abc\0hello")
                    conn.sendall(b'{"ref":"abc:1"}\n')
            stdout, _ = client.communicate(timeout=3)
        assert client.returncode == 1 and json.loads(stdout)["error"]["code"] == "delivery_uncertain"
        listener.setblocking(False)
        try:
            listener.accept()
        except BlockingIOError:
            pass
        else:
            raise AssertionError("replayed after a lost reply")
    print("shell fallback, literal arguments, concurrent waits, large frames and lost replies passed")


def migration():
    # Pre-0.2 databases have textual reasons, no protocol or event payloads.
    state.mkdir(mode=0o700)
    with sqlite3.connect(state / "pai.db") as db:
        db.executescript("""
            create table sessions(id text primary key, cwd text, parent text, program text,
                argv text, native text, can_load integer, commands text, status text, error text);
            create table turns(turn integer primary key, id text, sender text, prompt text,
                status text, result text, reason text);
            create table events(seq integer primary key, id text, turn integer,
                kind text, detail text, at integer);
            create table receipts(id text, sender text, key text, turn integer, primary key(id,sender,key));
            insert into turns values(1,'old','','saved','done','original','end_turn');
            insert into receipts values('old','','receipt',1);
            insert into events values(1,'old',1,'tool_call','legacy output',1);
            insert into turns values(2,'old','','possibly sent','running',NULL,'');
        """)
        db.execute(
            "insert into sessions values('old',?,'','','[]','native',1,'[]','idle','')",
            (str(project.resolve()),),
        )
    assert read("old:1")["result"] == "original"
    assert call("read", "--project", "--grep", "original")["matches"][0]["ref"] == "old:1"
    assert call("send", "old", "--key", "receipt", "saved")["ref"] == "old:1"
    assert call("read", "old:1", "--events")["events"][0]["detail"] == "legacy output"
    assert wait("old:2", 5)["error"]["code"] == "delivery_uncertain"
    assert read("old:2")["result"] == ""
    assert not call("read", "old", "--capabilities")["live"]
    kill()
    assert len(call("read", "old:2", "--events")["events"]) == 1
    # Invalid trailing bytes in legacy data cannot eat the matching span.
    kill()
    with sqlite3.connect(state / "pai.db") as db:
        db.execute("update turns set result=? where turn=1", (b"x" + b"\x80" * 200,))
    assert call("read", "old", "--grep", "x")["matches"][0]["excerpt"] == "x"
    print("in-place migration and idempotent recovery passed")


def contracts():
    def caps(sid):
        return call("read", sid, "--capabilities")

    assert call("read", "unknown", code=3)["error"]["code"] == "session_not_found"
    for mode, fault in [
        ("authentication", "auth_required"),
        ("quota", "quota_exceeded"),
        ("opaque", "acp_error"),
        ("wrong", "protocol_unsupported"),
        ("v2-none", "acp_unsupported"),
    ]:
        failure = call("new", "--", sys.executable, agent, mode, code=1)
        err = failure["error"]
        assert err["code"] == fault and not err["retryable"]
        assert call("read", failure["id"])["error"] == err
    for mode in ("ambiguous", "collision"):
        failure = call("new", "--model", "large", "--", sys.executable, agent, mode, code=1)
        assert failure["error"]["code"] == "model_unsupported"
    legacy = new("legacy", "--model", "large", "--effort", "high")
    assert caps(legacy)["protocol"] == 1
    assert caps(legacy)["model_selection"] == caps(legacy)["effort_selection"] == "supported"
    assert {o["method"] for o in call("read", legacy, "--config")["options"]} == {
        "session/set_model",
        "session/set_config_option",
    }
    ref = send(legacy, "hello")
    wait(ref)
    assert read(ref)["result"] == "large/high"
    wait(send(legacy, "config-change"))
    assert call("read", legacy)["model"] == "large" and call("read", legacy)["effort"] == ""
    call("stop", legacy, "--close")
    assert not caps(legacy)["live"] and caps(legacy)["commands"] == "unknown"
    assert call("send", legacy, "--resume")["model"] == "large"
    banner = new()
    q_ref = send(banner, "quota-banner")
    q_out = wait(q_ref, 5)
    assert q_out["status"] == "failed" and q_out["error"]["code"] == "quota_exceeded"
    assert not q_out["error"]["retryable"] and "Resets in 1h3m20s." in q_out["error"]["message"]
    assert "partial progress" in read(q_ref)["result"]
    qe_ref = send(banner, "quota-banner-emoji")
    qe_out = wait(qe_ref, 5)
    assert qe_out["status"] == "failed" and qe_out["error"]["code"] == "quota_exceeded"
    for benign in ("quota-prose", "quota-midline", "quota-then-tool", "quota-then-text"):
        assert wait(send(banner, benign))["status"] == "done"
    assert call("stop", banner, "--close")["status"] == "offline"
    assert call("stop", banner, "--close")["status"] == "offline"
    pending = new("pending")
    assert caps(pending)["commands"] == "pending"
    assert call("send", pending, "/echo", code=1)["error"]["code"] == "commands_pending"
    timeout = call("wait", pending, "--commands", "--timeout", "1", code=4)
    assert timeout["error"]["retryable"] and timeout["error"]["code"] == "wait_timeout"
    empty = new("empty")
    assert call("wait", empty, "--commands", "--timeout", "2")["availability"] == "unsupported"
    assert call("send", empty, "/echo", code=1)["error"]["code"] == "command_unsupported"
    late = new("late")
    assert call("wait", late, "--commands", "--timeout", "2")["availability"] == "supported"
    assert caps(new("fresh"))["resume"] == "unsupported"
    print("structured errors, command readiness, legacy and ambiguous selectors passed")

    snapshot = new("v2-empty")
    assert caps(snapshot)["commands"] == caps(snapshot)["model_selection"] == "unsupported"
    assert call("send", snapshot, "/stale", code=1)["error"]["code"] == "command_unsupported"
    sid = new("v2", "--model", "large", "--effort", "high")
    assert caps(sid)["protocol"] == 2 and caps(sid)["resume"] == "supported"
    assert call("read", sid)["effort"] == "high"
    assert [o["name"] for o in call("read", sid, "--commands")["commands"]] == ["echo"]
    ref = send(sid, "ack-last")
    follow = send(sid, "/echo hi")
    wait(follow)
    assert read(ref)["result"] == "one ack-last" and read(follow)["result"] == "one /echo hi"
    events = call("read", ref, "--events")["events"]
    assert [e["type"] for e in events[:3]] == ["completion", "tool", "progress"]
    assert events[1]["data"]["toolCallId"] == "t1"
    assert events[2]["data"]["completed"] == 1 and "PRIVATE" not in json.dumps(events)
    for text in ("hold", "held", "hook"):
        blocked = send(sid, text)
        queued = send(sid, "next")
        assert read(blocked)["status"] == "running" and read(queued)["status"] == "queued"
        call("stop", blocked)
        err = wait(blocked, 5)["error"]
        assert err["code"] == ("acp_invalid_params" if text == "hook" else "turn_cancelled")
        wait(queued)
    ref = send(sid, "permission")
    ticket = wait(ref, 6)
    assert ticket["permission"]["title"] == "Review"
    call("send", sid, "--select", ticket["ticket"], "no")
    wait(ref)
    withdrawn = send(sid, "withdraw")
    # Both frames can arrive in different socket reads.
    for _ in range(200):
        if read(withdrawn)["status"] == "done":
            break
        time.sleep(0.01)
    wait(withdrawn)
    events = call("read", withdrawn, "--events")["events"]
    assert len([e for e in events if e["kind"] == "permission_cancelled"]) == 1
    assert wait(send(sid, "no-reason"), 5)["status"] == "incomplete"
    failure = send(sid, "failure")
    err = wait(failure, 5)["error"]
    assert err["code"] == "auth_required" and err["rpc_code"] == -32000
    assert read(failure)["error"] == err
    native = call("read", sid)["native"]
    for text in ("mismatch", "unknown"):
        uncertain = send(sid, text)
        assert wait(uncertain, 5)["error"]["code"] == "delivery_uncertain"
        assert call("send", sid, "--resume")["native"] == native
    for mode in ("v2-no-sync", "v2-busy"):
        busy = new(mode)
        call("stop", busy, "--close")
        assert call("send", busy, "--resume", code=1)["error"]["code"] == "session_busy"
    kill()
    assert read(failure)["error"] == err and wait(failure, 5)["error"] == err
    print("v2 insertion, foreground ordering, cancellation, message replacement and resume passed")


def drivers():
    path = root / "native"
    path.mkdir()
    original = env["PATH"]
    env["PATH"] = str(path)
    fixture = Path(__file__).with_name("native.py").read_text()
    names = ["codex", "claude", "pi"]
    for name in names:
        wrapper = path / name
        wrapper.write_text(f"#!{sys.executable}\n" + fixture)
        wrapper.chmod(0o700)
    assert call("--help")["exit_codes"]["6"] == "operator_required"
    rows = call("ls", "--harnesses", "--installed")["harnesses"]
    assert {h["driver"] for h in rows} == set(names)
    assert all(h["native_installed"] and not h["acp_installed"] for h in rows)
    assert call("new", "agy", "--driver", "native", code=2)["error"]["code"] == "driver_unsupported"
    call("new", "codex", "--driver", "acp", code=2)
    call("new", "codex-acp", code=2)
    call("new", "codex", "--", "--sandbox", "bypass", code=2)
    call("new", "codex", "--model", "other-cwd", code=1)
    call("new", "codex", "--model", "unknown", code=1)
    call("new", "pi", "--effort", "unconfirmed", code=1)
    with ThreadPoolExecutor(3) as pool:
        opened = list(
            pool.map(lambda name: call("new", name, "--driver", "native", "--effort", "high"), names)
        )
    for name in names:
        empty = call("new", name)["id"]
        call("stop", empty, "--close")
        assert call("read", empty, "--capabilities")["wake"] == "unavailable"
        call("send", empty, "--key", "empty", "--wake", "no", code=1)
        assert not call("read", empty, "--queue")["refs"]
    for name, session in zip(names, opened):
        sid = session["id"]
        assert session["driver"] == name and session["native"]
        caps = call("read", sid, "--capabilities")
        assert caps["driver"] == name and caps["protocol"] is None and caps["usage_events"] == "supported"
        assert caps["permissions"] == ("native_policy" if name == "pi" else "operator_once")
        assert "PRIVATE" not in json.dumps(call("read", sid, "--config"))
        cmds = call("read", sid, "--commands")
        assert "PRIVATE" not in json.dumps(cmds)
        if name == "codex":
            call("send", sid, "/audit", code=1)
            assert wait(send(sid, "quota"), 5)["error"]["code"] == "quota_exceeded"
        else:
            assert wait(send(sid, "/audit"))["status"] == "done"
        if name == "claude":
            assert wait(send(sid, "login"), 5)["error"]["code"] == "auth_required"
            assert next(w for w in call("ls", "--health")["workers"] if w["id"] == sid)["auth"] == "required"
        if name == "pi":
            assert call("wait", send(sid, "early"), "--result")["result"] == "echo early"
        else:
            ref = send(sid, "approve")
            ticket = wait(ref, 6)
            assert "PRIVATE" in json.dumps(ticket["request"])
            assert "request" not in call("wait", ref, code=6, sender=sid)
            call("send", sid, "--select", ticket["ticket"], "allow", code=1, sender=sid)
            call("send", sid, "--select", ticket["ticket"], "allow")
            wait(ref)
        if name == "codex":
            assert caps["fork"] == "supported"
            child = call("new", "codex", "--fork", sid)
            assert child["fork_id"] == sid and child["native"] != session["native"]
            assert not call("read", child["id"])["turns"]
            call("stop", child["id"], "--close")
            call("new", "codex", "--fork", sid, cwd=root, code=3)
            call("new", "pi", "--fork", sid, code=2)
            call("new", "codex", "--fork", sid, "--from", ref, code=2)
        else:
            call("new", "codex", "--fork", sid, code=1)
        question = send(sid, "ask")
        blocker = wait(question, 6)
        assert blocker["status"] == "question" and "permission" not in blocker
        before = call("read", question, "--events")["events"]
        assert before[0]["kind"] == "question"
        assert [(e["kind"], e["data"]["toolCallId"]) for e in reversed(before) if e["type"] == "tool"] == [
            (k, tool) for tool in ("t0", "t1") for k in ("tool_call", "tool_call_update")
        ]
        assert blocker["questions"][0]["choices"][1]["label"] == "No"
        assert "PRIVATE" not in json.dumps(call("wait", question, sender=sid, code=6))
        ticket = blocker["ticket"]
        picks = "2,1" if name == "codex" else "2"
        call("send", sid, "--select", ticket, "allow", code=1)
        call("send", sid, "--answer", ticket, "99", code=1)
        call("send", sid, "--answer", ticket, picks, sender=sid, code=1)
        call("send", sid, "--answer", ticket, picks)
        wait(question)
        call("send", sid, "--answer", ticket, picks, code=1)
        if name == "codex":
            assert caps["steer"] == "supported"
            health = call("ls", "--health")
            assert "PRIVATE" not in json.dumps(health)
            assert next(w for w in health["workers"] if w["id"] == sid)["auth"] == "account_present"
            wait(send(sid, "secret"))
            ref = send(sid, "cancel-question")
            pending = wait(ref, 6)
            call("stop", ref)
            assert wait(ref, 5)["status"] == "cancelled"
            call("send", sid, "--answer", pending["ticket"], "1,1", code=1)
            for text, outcome in (("steer", "steered"), ("reject-steer", "steer_failed")):
                ref = send(sid, text)
                for _ in range(100):
                    if any(e["type"] == "tool" for e in call("read", ref, "--events")["events"]):
                        break
                    time.sleep(0.01)
                call("send", question, "--steer", "wrong turn", code=3)
                response = call("send", ref, "--steer", "redirect")
                assert response["status"] == "steer_requested"
                wait(ref)
                assert any(
                    e["kind"] == outcome and e["detail"] == response["seq"]
                    for e in call("read", ref, "--events")["events"]
                )
        else:
            call("send", question, "--steer", "no", code=1)
        if name in ("codex", "pi"):
            assert caps["compact"] == "supported"
            assert call("read", sid, "--context")["context"] == {"tokens": 72, "window": 4000}
            ref = call("send", sid, "--key", "shrink", "--compact")["ref"]
            assert wait(ref)["reason"] == "compacted" and read(ref)["kind"] == "compact"
            assert call("send", sid, "--key", "shrink", "--compact")["ref"] == ref
            call("send", sid, "--key", "shrink", "different", code=2)
            call("read", ref, "--packet", code=1)
        else:
            assert call("read", sid, "--context")["context"] is None
            call("send", sid, "--compact", code=1)
        blocked = send(sid, "hold")
        call("send", sid, "--compact", code=1)
        if name == "codex":
            call("new", "codex", "--fork", sid, code=1)
        second = call("send", sid, "--key", "receipt", "follow")["ref"]
        assert read(second)["status"] == "queued"
        call("stop", blocked)
        assert wait(blocked, 5)["status"] == "cancelled"
        assert call("wait", second, "--result", "--timeout", "5")["result"] == "echo follow"
        events = call("read", second, "--events")["events"]
        assert any(e["type"] == "usage" and e["data"]["output_tokens"] == 9 for e in events)
        usage = call("read", second, "--progress")["progress"]["usage"]
        assert usage["scope"] == {"pi": "message", "claude": "turn", "codex": "thread"}[name]
        assert (usage["input_tokens"], usage["output_tokens"]) == (80, 9)
        if name != "pi":
            assert usage["cache_read_tokens"] == 27
        assert call("read", second, "--brief")["projection"] == "final"
        assert "PRIVATE" not in json.dumps(call("read", sid, "--events"))
        assert "PRIVATE" not in json.dumps(call("read", sid, "--limit", "20"))
        cursor = events[0]["seq"]
        call("wait", sid, "--after", "0", code=3, cwd=root)
        call("wait", sid, "--after", "-1", code=2)
        with ThreadPoolExecutor(1) as pool:
            watcher = pool.submit(call, "wait", sid, "--after", cursor, "--timeout", "3")
            ref = send(sid, "progress")
            page = watcher.result()
            assert page["events"][0]["kind"] == "queued"
            assert int(page["cursor"]) > int(cursor)
            wait(ref)
        if name == "pi":
            for prompt, expected in (
                ("multi-usage", {"scope": "message", "input_tokens": 85, "output_tokens": 11, "reports": 2}),
                ("too-many-reports", {"scope": "message", "truncated": True}),
            ):
                sample = send(sid, prompt)
                wait(sample)
                assert call("read", sample, "--progress")["progress"]["usage"] == expected
        call("stop", sid, "--close")
        assert call("read", sid, "--capabilities")["wake"] == "eligible"
        wake = ("send", sid, "--key", "wake", "--wake", "follow again")
        receipt = call(*wake)
        assert wait(receipt["ref"])["status"] == "done"
        assert call("read", sid)["native"] == session["native"]
        assert call(*wake) == receipt and call("read", sid, "--capabilities")["wake"] == "live"
        # A malformed frame immediately following tool updates must end the
        # batch before recovery opens another transaction.
        bad = send(sid, "bad-progress")
        assert wait(bad, 5)["status"] == "uncertain"
        assert [e["kind"] for e in call("read", bad, "--events")["events"]] == [
            "uncertain",
            "tool_call_update",
            "tool_call",
            "tool_call_update",
            "tool_call",
            "running",
            "queued",
        ]
        assert call("send", sid, "--resume")["native"] == session["native"]
        assert wait(send(sid, "mismatch" if name == "codex" else "crash"), 5)["status"] == "uncertain"
    kill()
    env["PATH"] = original
    for session in opened:
        sid = session["id"]
        assert call("send", sid, "--resume")["native"] == session["native"]
        receipt = call("send", sid, "--key", "receipt", "follow")
        assert call("wait", receipt["ref"], "--result")["result"] == "echo follow"
        call("stop", sid, "--close")
    print("native drivers, consent, cancellation, event cursors, error and restart checks passed")


def run():
    assert call("--version")["version"] == "0.8.1"
    call("send", code=2)
    with ThreadPoolExecutor(8) as pool:
        assert all(r["sessions"] == [] for r in pool.map(lambda _: call("ls"), range(12)))
    assert state.stat().st_mode & 0o077 == 0
    a = new("independent")
    b = new("", "--parent", a)
    assert call("ls")["sessions"][0]["parent"] == a
    assert call("ls", cwd=root)["sessions"] == []
    call("read", a, cwd=root, code=3)
    call("ls", sender=a, cwd=root, code=3)
    call("new", "--parent", a, "--", sys.executable, agent, cwd=root, code=3)
    call("send", a, "/missing", code=1)
    assert call("read", a, "--commands")["commands"][0]["name"] == "echo"
    for value in ("5m", "5x", "1.5", "-1", "1_0", "99999999999999999999"):
        call("read", a, "--limit", value, code=2)
        call("wait", a, "--timeout", value, code=2)
    wait(send(a, "/tmp/example.txt review this path"))
    hold = send(a, "hold")
    queued = send(a, "after")
    dropped = send(a, "skip")
    assert read(queued)["status"] == "queued"
    call("stop", dropped)
    assert wait(dropped, 5)["status"] == "cancelled"
    check_constraints(hold, queued, dropped)
    invalid_delivery(a)
    for suffix in ("", "01", "1.0", "1e0", "1:2", "9223372036854775808"):
        call("stop", a + ":" + suffix, code=2)
        call("wait", a + ":" + suffix, code=2)
    assert call("read", a)["status"] == "running"
    assert call("ls")["sessions"][1]["queued"] == "1"
    other = send(b, "/echo 派", sender=a)
    assert call("wait", hold, other, "--timeout", "3")["ref"] == other
    assert read(other)["result"] == "echo /echo 派" and read(other)["sender"] == a
    call("wait", hold, "--timeout", "1", code=4)
    call("stop", hold)
    assert wait(hold, 5)["status"] == "cancelled"
    wait(queued)
    assert read(queued)["result"] == "echo after"
    assert call("read", a)["status"] == "idle"
    assert len(call("read", a, "--limit", "2")["turns"]) == 2
    call("read", a, "--limit", "0", code=2)
    print("parallel workers, serialization, cancellation and workspace checks passed")

    with ThreadPoolExecutor(8) as pool:
        dedup = list(pool.map(lambda _: call("send", a, "--key", "task-1", "one")["ref"], range(8)))
        assert len(set(dedup)) == 1
        wait(dedup[0])
        call("send", a, "--key", "task-1", "different", code=2)
        refs = list(pool.map(lambda n: send(a, str(n)), range(24)))
        list(pool.map(wait, refs))
        for n, result in enumerate(pool.map(read, refs)):
            assert result["result"] == f"echo {n}"
    ev = call("read", a, "--events")["events"]
    assert len(ev) == 50
    assert len({r["seq"] for r in ev}) == 50
    assert wait(send(a, "fail"), 5)["status"] == "failed"
    probe = send(a, "probe")
    wait(probe)
    assert read(probe)["result"] == "client refused"
    blocked = send(b, "revoke")
    stale = send(b, "/echo expired")
    call("stop", blocked)
    assert wait(stale, 5)["reason"] == "command no longer available"
    assert wait(send(a, "limited"), 5)["status"] == "incomplete"
    for opt in ("reject_once", "allow_once", "cancel"):
        perm = send(a, "permission")
        blocked = send(a, "blocked")
        req = wait(blocked, 6)
        assert call("read", a)["status"] == "permission"
        assert next(s for s in call("ls")["sessions"] if s["id"] == a)["status"] == "permission"
        assert req["request"]["toolCall"]["title"] == "Check file"
        peer = call("wait", perm, sender=b, code=6)
        assert "request" not in peer and req["permission"] == peer["permission"]
        assert req["ref"] == perm
        assert [o["kind"] for o in req["permission"]["choices"]] == ["allow_once", "reject_once"]
        ticket = req["ticket"]
        call("send", a, "--select", ticket, "allow_always", code=1)
        call("send", a, "--select", ticket, "allow_once", code=1, sender=b)
        if opt == "cancel":
            call("stop", perm)
            assert wait(perm, 5)["status"] == "cancelled"
        else:
            call("send", a, "--select", ticket, opt)
            wait(perm)
            assert read(perm)["result"] == opt
        call("send", a, "--select", ticket, "allow_once", code=1)
        wait(blocked)
    multiple = send(a, "multiple")
    first = wait(multiple, 6)
    call("send", a, "--select", first["ticket"], "reject_once")
    second = wait(multiple, 6)
    assert first["ticket"] != second["ticket"]
    call("send", a, "--select", second["ticket"], "allow_once")
    wait(multiple)
    oversized = send(new(), "oversized")
    assert wait(oversized, 5)["reason"] == "answer exceeds 1 MiB"
    large = send(b, "large")
    wait(large)
    short_result = read(b)
    assert short_result["truncated"] and short_result["result_truncated"]
    assert not read(large)["truncated"]
    assert read(large)["result"] == "x" * 786432
    # Quotes, controls and multibyte text at every offset in a 16-byte
    # block must survive both the harness pipe and single-line IPC.
    mixed = "".join(
        "a" * i + special + "z" * (48 - i)
        for i in range(32)
        for special in ('"', "\\", "\n", "\r", "\t", "\x01", "\x7f", "派", "🚀", "e\u0301")
    )
    exact = send(b, "-", stdin=mixed)
    assert call("wait", exact, "--result")["result"] == "echo " + mixed
    assert read(exact)["prompt"] == mixed and read(exact)["result"] == "echo " + mixed
    long_ref = send(b, "派" * 6000)
    wait(long_ref)
    assert read(b)["prompt_truncated"] and not read(long_ref)["prompt_truncated"]
    assert call("read", b + ":999999999", "--events", code=3)["error"]["code"] == "turn_not_found"
    assert short_result["result"].endswith("…")
    short = send(b, "small")
    wait(short)
    assert read(short)["result"] == "echo small"
    print("concurrent submissions, partial results and permission checks passed")

    call("send", a, "-", stdin="invalid\x00message", code=2)
    src = send(a, "-", stdin="派" * 21000)
    wait(src)
    fields = ["--objective", "review", "--decisions", "odin", "--artifacts", "main.odin", "--open", "verify"]
    packet = call("read", src, "--packet", *fields)
    assert packet["truncated"] and "PRIVATE" not in str(packet)
    assert packet["request"] == "派" * (1024 // 3) + "…"
    assert packet["result"] == "echo " + "派" * ((4096 - 5) // 3) + "…"
    assert packet["source"] == src and packet["workspace"] == str(project.resolve())
    assert len(json.dumps(packet, ensure_ascii=False).encode()) < 12288
    create = ("new", "--key", "review", "--from", src, *fields, "--", sys.executable, agent)
    with ThreadPoolExecutor(8) as pool:
        copies = list(pool.map(lambda _: call(*create), range(8)))
    handoff = copies[0]
    assert len({(v["id"], v["ref"]) for v in copies}) == 1
    assert call(*create, "wrong", code=2)["error"]["code"] == "key_conflict"
    dst = handoff["id"]
    assert handoff["ref"].startswith(dst + ":")
    wait(handoff["ref"])
    assert [t["ref"] for t in call("read", dst, "--limit", "20")["turns"]] == [handoff["ref"]]
    held = send(dst, "hold")
    queue = [send(dst, str(i)) for i in range(21)]
    assert call("read", dst, "--limit", "20")["active_ref"] == held
    assert next(s for s in call("ls")["sessions"] if s["id"] == dst)["active_ref"] == held
    assert call("read", dst, "--queue")["refs"] == queue
    for item in queue:
        call("stop", item)
    call("stop", held)
    wait(held, 5)
    bad_setup = ("new", "--key", "bad-setup", "--from", src, "--", sys.executable, agent, "wrong")
    failed = call(*bad_setup, code=1)
    assert call(*bad_setup, code=1)["ref"] == failed["ref"]
    assert wait(failed["ref"], 5)["status"] == "failed"
    assert read(failed["ref"])["reason"] == failed["error"]["message"]
    assert read(failed["ref"])["error"] == failed["error"]
    assert call("ls")["sessions"][0]["queued"] == "0"
    assert json.loads(read(handoff["ref"])["prompt"]) == packet
    call("new", "--from", src, "--", sys.executable, agent, cwd=root, code=3)
    flags = ["--from", src, "--model", "large", "--effort", "high"]
    configured = call("new", *flags, "--", sys.executable, agent, "options")
    sid = configured["id"]
    assert configured["model"] == "large" and configured["effort"] == "high"
    wait(configured["ref"])
    assert read(configured["ref"])["result"] == "large/high"
    options = call("read", sid, "--config")["options"]
    assert [o["id"] for o in options] == ["engine", "reason"]
    assert options[0]["values"] == ["small", "large"]
    wait(send(sid, "config-change"))
    assert call("read", sid)["effort"] == "low"
    call("stop", sid, "--close")
    restored = call("send", sid, "--resume")
    assert restored["model"] == "large" and restored["effort"] == "high"
    for mode in ("ignored", ""):
        refused = call("new", *flags, "--", sys.executable, agent, mode, code=1)
        assert refused["status"] == "failed" and "model" in refused["error"]["message"]
        assert wait(refused["ref"], 5)["status"] == "failed"
        assert not any(e["kind"] == "running" for e in call("read", refused["ref"], "--events")["events"])
    new("options", "--effort", "high", code=1)
    new("options", "--model", "no-such-model", code=1)
    call("new", "--model", "small", "--model", "large", "--", sys.executable, agent, code=2)
    assert call("read", a, "--config")["options"] == []
    parent = send(a, "delegate")
    wait(parent)
    child = read(parent)["result"]
    assert read(child)["result"] == "echo hello"
    assert call("ls")["sessions"][0]["parent"] == a
    assert read(child)["sender"] == a
    print("scoped handoff and nested agent invocation passed")

    stubborn = new()
    abandoned = send(stubborn, "ignore-cancel")
    call("stop", abandoned)
    assert call("read", stubborn)["status"] == "cancelling"
    assert call("read", abandoned, "--progress")["progress"]["cancelling_seconds"] >= 0
    call("stop", abandoned, code=3)
    assert call("wait", abandoned, "--timeout", "9", code=5)["status"] == "uncertain"
    assert read(abandoned)["reason"] == "harness deadline expired"
    new("wrong", code=1)
    fresh = new("fresh")
    call("stop", fresh, "--close")
    call("send", fresh, "--resume", code=1)
    for mode in ("lost", "swapped"):
        lost = new(mode)
        native = call("read", lost)["native"]
        call("stop", lost, "--close")
        call("send", lost, "--resume", code=1)
        offline = call("read", lost)
        assert offline["native"] == native and offline["status"] == "offline"
    for text in ("crash", "broken", "wrong-id"):
        assert wait(send(b, text), 5)["status"] == "uncertain"
        call("send", b, "--resume")
    duplicate = send(b, "duplicate")
    # Both requests may reach the daemon in separate socket reads.
    for _ in range(100):
        if read(duplicate)["status"] == "uncertain":
            break
        time.sleep(0.01)
    assert wait(duplicate, 5)["reason"] == "duplicate permission id"
    call("send", b, "--resume")
    before = call("read", a)["native"]
    old = call("send", a, "--key", "pending", "hold")["ref"]
    command = send(a, "/echo after restart")
    later = send(a, "not yet")
    silent = new("silent")
    send(silent, "hold")
    blocked = send(silent, "/echo retained")
    with ThreadPoolExecutor(1) as pool:
        opening = pool.submit(call, "new", "--from", src, "--", sys.executable, agent, "unopened", code=1)
        for _ in range(300):
            if (project / "unopened").exists() and (project / "unopened").stat().st_size:
                break
            time.sleep(0.01)
        unopened = (project / "unopened").read_text()
        stranded = read(unopened)["ref"]
        kill()
        assert "disconnected" in opening.result()["error"]["message"]
    assert wait(stranded, 5)["status"] == "failed"
    assert read(stranded)["reason"] == "daemon restarted"
    assert wait(old, 5)["status"] == "uncertain"
    assert call(*create)["ref"] == handoff["ref"]
    assert call("send", a, "--key", "pending", "hold")["ref"] == old
    assert read(later)["status"] == "queued"
    wait(later, 5)
    call("send", a, "unsafe retry", code=1)
    assert call("send", a, "--resume")["native"] == before
    wait(later)
    assert read(command)["result"] == "echo /echo after restart"
    assert any(e["kind"] == "offline" for e in call("read", a, "--events")["events"])
    call("send", silent, "--resume")
    assert "offline" in wait(blocked, 5)["error"]["message"]
    assert read(blocked)["status"] == "queued"
    call("stop", blocked)
    assert read(later)["result"] == "echo not yet"
    assert read(old)["status"] == "uncertain"
    assert [e["kind"] for e in call("read", old, "--events")["events"]] == ["uncertain", "running", "queued"]
    call("stop", a, "--close")
    print("negotiation, failure, crash recovery and replay checks passed")

    burst = send(new(), "burst")
    wait(burst)
    assert read(burst)["result"] == "burst done"
    assert call("read", burst, "--progress")["progress"]["tool_calls"] == 1
    mailbox = burst.split(":")[0]
    first = call("wait", mailbox, "--after", "0", "--timeout", "1")
    second = call("wait", mailbox, "--after", first["cursor"], "--timeout", "1")
    assert len(first["events"]) == len(second["events"]) == 50
    assert first["cursor"] == first["events"][-1]["seq"]
    seqs = [int(e["seq"]) for e in first["events"] + second["events"]]
    assert seqs == sorted(set(seqs))
    latest = call("read", mailbox, "--events")["events"][0]["seq"]
    # A named wait can skip the entire tool stream. The same cursor on
    # an unfiltered project wait must still see those updates in order.
    page = call("wait", mailbox, "--event", "completed", "--after", first["cursor"], "--timeout", "1")
    assert page["cursor"] == latest and [e["event"] for e in page["events"]] == ["turn.completed"]
    assert (
        call("wait", "--project", "--after", first["cursor"], "--timeout", "1")["events"] == second["events"]
    )
    assert call("read", mailbox, "--context")["context"] is None
    call("wait", mailbox, "--after", latest, "--timeout", "1", code=4)
    with sqlite3.connect(state / "pai.db") as db:
        events = db.execute(
            "select kind,data from events where turn=? order by seq", (burst.split(":")[1],)
        ).fetchall()
        assert len(events) == 4004 and events[2][0] == "tool_call"
        assert events[-2][0] == "tool_call_update" and json.loads(events[-2][1])["title"] == "3999"
        assert call("read", burst, "--events")["events"][1]["detail"] == "tool1 in_progress 3999"
        assert events[-1][0] == "done"

    saved = new("save")
    call("stop", saved, "--close")
    assert (project / f"native-{saved}.saved").exists()
    stuck = new("stuck")
    with ThreadPoolExecutor(1) as pool:
        closing = pool.submit(call, "stop", stuck, "--close")
        for _ in range(150):
            if (project / f"native-{stuck}.closing").exists():
                break
            time.sleep(0.01)
        assert "closing" in call("send", stuck, "--resume", code=1)["error"]["message"]
        wait(send(new(), "continue"))
        assert not closing.done()
        assert closing.result()["status"] == "offline"
    assert not (project / f"native-{stuck}.saved").exists()

    def plain(*args, code=0):
        p = subprocess.run(
            [pai, *args], cwd=project, env=env, text=True, capture_output=True, check=False, timeout=10
        )
        assert p.returncode == code, (args, p.stderr)
        return (p.stderr if code else p.stdout).strip()

    demo = plain("new", "--", sys.executable, agent)
    assert demo in plain("ls")
    ref = plain("send", demo, "hello")
    assert ref in plain("wait", ref)
    assert "echo hello" in plain("read", ref)
    assert plain("stop", demo, "--close") == "offline"
    assert "offline" in plain("send", demo, "--select", "1", "allow_once", code=1)
    assert "limit" in plain("read", demo, "--limit", "1m", code=2)
    closing = new("save")
    outstanding = send(closing, "hold")
    pid = int((state / "daemon.lock").read_text())
    os.kill(pid, signal.SIGTERM)
    for _ in range(300):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        time.sleep(0.01)
    assert (project / f"native-{closing}.saved").exists()
    assert wait(outstanding, 5)["status"] == "uncertain"
    print("event batches, graceful release, escalation and daemon shutdown passed")


def result_streams():
    def stream(*args):
        sock = socket.socket(socket.AF_UNIX)
        sock.settimeout(5)
        here = Path.cwd()
        try:
            os.chdir(state)
            sock.connect("pai.sock")
        finally:
            os.chdir(here)
        body = "\0".join((str(project.resolve()), "", *args)).encode()
        sock.sendall(f"P5 {len(body)}\n".encode() + body)
        return sock

    def finish(sock):
        with sock.makefile("rb") as f:
            return f.read()

    sid = new()
    good = send(sid, "unicode-result")
    failed = send(sid, "partial-result")
    expected = "".join("a" + ('派🚀e\u0301\n\t"\\\x01' + str(i)) * 8192 for i in range(6))
    assert wait(failed, 5)["status"] == "incomplete"
    assert read(good)["result"] == expected
    packet = call("read", good, "--packet")
    assert (
        packet["truncated"] and packet["result"] == expected.encode()[:4096].decode("utf-8", "ignore") + "…"
    )
    clipped = expected.encode()[:65536].decode("utf-8", "ignore") + "…"
    assert read(sid)["result"] == clipped
    assert call("wait", failed, "--result", code=5)["result"] == expected
    call("stop", sid, "--close")
    with stream("--json", "read", good) as pending:
        assert pending.recv(1) == b"{"
        # This bounded deletion must be atomic even when the older of
        # the two target rows is still backing a partially sent reply.
        assert call("stop", sid, "--prune", "0", code=1)["error"]["code"] == "session_busy"
        assert not read(failed)["pruned"]
        with stream("wait", good, "--result") as plain:
            assert finish(plain) == expected.encode() + b"\n\x000o"
        with stream("read", good) as plain:
            assert finish(plain) == f"{good} done end_turn\n{expected}\n".encode() + b"\x000o"
        with stream("wait", failed, "--result") as error:
            body = finish(error)
            assert body.endswith(b"\n\x005e") and json.loads(body[:-3])["result"] == expected
        with stream("--json", "wait", failed, "--result") as error:
            body = finish(error)
            assert body.endswith(b"\n\x005o") and json.loads(body[:-3])["result"] == expected
        body = b"{" + finish(pending)
        assert body.endswith(b"\n\x000o") and json.loads(body[:-3])["turns"][0]["result"] == expected
    with stream("read", failed) as abandoned:
        assert abandoned.recv(1)
    assert call("read", good, cwd=root, code=3)["error"]["code"] == "session_not_found"
    assert call("stop", sid, "--prune", "0")["count"] == 2
    assert call("wait", good, "--result", code=3)["error"]["code"] == "history_pruned"
    # Short answers use the normal encoder. Require the cached stream
    # to produce the exact same bytes, including collisions and legacy
    # invalid UTF-8. Exercise both sides of every multibyte boundary.
    sid = new()
    ref = send(sid, "stored")
    wait(ref)
    call("stop", sid, "--close")

    def encoded_result(data):
        with sqlite3.connect(state / "pai.db") as db:
            db.execute("update turns set result=cast(? as text) where turn=?", (data, ref.split(":")[1]))
        db.close()
        with stream("--json", "wait", ref, "--result") as sock:
            response = finish(sock)
        assert response.endswith(b"\n\x000o") and response.count(b"\n") == 1
        wire = response[:-4].decode()
        start = wire.index('"result"') + len('"result"')
        field = wire[start:].lstrip(" :\t")
        decoded, end = json.JSONDecoder().raw_decode(field)
        assert json.loads(wire)["result"] == decoded
        return field[1 : end - 1]

    sample = (
        "".join(chr(i) for i in range(256))
        + "e\u0301派🚀\u2028\u2029\u202e\u200d\ufffd\U0010ffff"
        + "".join(chr(i * 127) for i in range(1, 300))
    ).encode() + b"\xff\x80\xc0\xaf"
    escaped = encoded_result(sample)
    assert encoded_result(sample * 128) == escaped * 128
    # The first window is on the stack. Read-ahead then covers four
    # windows at a time. Straddle hits and refills at windows 5 and 9.
    # Keep enough data left to qualify even at the earliest split.
    tail = "!" * (96 * 1024)
    for window in (1, 2, 3, 4, 5, 6, 9):
        for ch in ("é", "派", "🚀"):
            for before in range(len(ch.encode()) + 1):
                prefix = "x" * (window * 28 * 1024 - before)
                text = prefix + ch + tail
                assert encoded_result(text.encode()) == text, (window, ch, before)
    # A page can mix short, empty and clipped results. A new turn must
    # not replace an older snapshot or reorder the remaining rows.
    sid = new()
    refs = [send(sid, f"large:{i}") for i in range(7)]
    active = send(sid, "hold")
    wait(refs[-1])
    small = send(sid, "next")
    with stream("--json", "read", sid, "--limit", "20") as page:
        assert page.recv(1) == b"{"
        call("stop", active)
        wait(small)
        call("stop", sid, "--close")
        assert call("stop", sid, "--prune", "8", code=1)["error"]["code"] == "session_busy"
        body = b"{" + finish(page)
        assert body.endswith(b"\n\x000o")
        snapshot = json.loads(body[:-3])["turns"]
        assert [t["ref"] for t in snapshot] == [small, active, *reversed(refs)]
        assert [t["status"] for t in snapshot[:2]] == ["queued", "running"]
        assert all(t["result"] == "" for t in snapshot[:2])
    rows = call("read", sid, "--limit", "20")["turns"]
    assert rows[0]["result"] == "echo next" and rows[2:] == snapshot[2:]
    for i, row in enumerate(reversed(rows[2:])):
        assert row["result"] == f"large:{i}/0".ljust(65536, "x") + "…"
    with stream("read", sid, "--limit", "20") as plain:
        rendered = "".join(f"{t['ref']} {t['status']} {t['reason']}\n{t['result']}\n" for t in rows)
        assert finish(plain) == rendered.encode() + b"\x000o"
    assert call("stop", sid, "--prune", "8")["count"] == 1
    # Exhaust read-ahead capacity, then abandon half of the readers.
    # The others must continue with the right offsets even if they
    # switch from a stack window to a larger buffer partway through.
    from contextlib import ExitStack

    with ExitStack() as group:
        clients = []
        for i in range(18):
            idx = i % 6 + 1
            sock = group.enter_context(stream("--json", "wait", refs[idx], "--result"))
            taken = bytearray()
            while len(taken) < 65536:
                data = sock.recv(65536 - len(taken))
                assert data
                taken.extend(data)
            clients.append((sock, idx, bytes(taken)))
        for sock, _, _ in clients[:9]:
            sock.close()
        for sock, idx, prefix in clients[9:]:
            response = prefix + finish(sock)
            assert response.endswith(b"\n\x000o")
            expected = "".join(f"large:{idx}/{i}".ljust(131072, "x") for i in range(6))
            assert json.loads(response[:-4])["result"] == expected
    # Inject a storage fault outside Pai in this disposable database.
    # A stalled socket must neither hold a SQLite transaction nor turn a
    # partial result into a successful reply. Other clients keep working.
    before = (state / "daemon.lock").read_text()
    with stream("--json", "read", refs[-1]) as broken:
        assert broken.recv(1) == b"{"
        with sqlite3.connect(state / "pai.db", timeout=1) as db:
            db.execute("update turns set result='' where turn=?", (refs[-1].split(":")[1],))
        db.close()
        assert b"\x00" not in finish(broken)
    assert read(small)["result"] == "echo next"
    assert (state / "daemon.lock").read_text() == before
    print("streamed UTF-8 results, page snapshots, failed refills, client loss and atomic prune passed")


def resources():
    assert call("ls", "--health")["limits"]["idle_seconds"] == 600
    kill()
    config = state / "limits.json"
    config.write_text('{"workres": 2}')
    assert not call("ls", "--health")["limits_valid"]
    error = call("new", "--", sys.executable, agent, code=1)["error"]
    assert error["code"] == "invalid_limits"
    kill()
    config.write_text(json.dumps({"workers": 2, "queue": 2, "total_queue": 3, "idle_seconds": 1}))
    a = new("", "--key", "alpha")
    b = new()
    health = call("ls", "--health")
    assert health["limits_valid"] and health["live"] == health["limits"]["workers"] == 2
    assert all(w["installed"] and w["negotiated"] and w["auth"] == "unknown" for w in health["workers"])
    assert not call("ls", "--health", cwd=root)["workers"]
    assert new("", "--key", "alpha") == a
    assert call("send", a, "--compact", code=1)["error"]["code"] == "driver_unsupported"
    error = call("new", "--", sys.executable, agent, code=1)["error"]
    assert error["code"] == "worker_limit" and error["retryable"]
    held = send(a, "hold")
    first = call("send", a, "--key", "one", "secret body")["ref"]
    second = send(a, "second")
    assert call("send", a, "--key", "one", "secret body")["ref"] == first
    error = call("send", a, "overflow", code=1)["error"]
    assert error["code"] == "queue_full" and error["retryable"]
    blocked = send(b, "hold")
    later = send(b, "later")
    assert call("send", b, "overflow", code=1)["error"]["code"] == "queue_full"
    assert call("read", a, "--queue")["refs"] == [first, second]
    call("stop", blocked)
    wait(later)
    call("stop", a, "--prune", "0", code=1)
    for _ in range(60):
        if call("read", b)["status"] == "offline":
            break
        time.sleep(0.05)
    assert call("ls", "--health")["dormant_here"] == 1
    assert call("stop", b, "--close")["status"] == "offline"
    cursor = call("read", b, "--events")["events"][0]["seq"]
    notice = ("send", b, "--key", "ping", "--notify", "ready")
    posted = call(*notice, sender=a)
    assert posted == call(*notice, sender=a)
    assert call(*notice[:-1], "changed", sender=a, code=2)["error"]["code"] == "key_conflict"
    (event,) = call("wait", b, "--after", cursor)["events"]
    assert event["seq"] == posted["seq"] and event["kind"] == "notification"
    assert event["data"]["sender"] == a and event["detail"] == "ready"
    assert read(b)["ref"] == later and call("read", b)["status"] == "offline"
    call("send", b, "--notify", "a" * 4097, code=2)
    call("send", b, "--resume")
    assert wait(send(b, "fail"), 5)["status"] == "failed"
    after_fail = call("read", b, "--events")["events"][0]["seq"]
    call("wait", b, "--event", "session.closed", "--after", after_fail, "--timeout", "2", code=4)
    assert call("read", b)["status"] == "idle"
    assert call("read", a)["active_ref"] == held
    call("stop", held)
    wait(second)
    call("stop", a, "--close")
    call("stop", a, "--prune", "1", sender=b, code=1)
    assert call("stop", a, "--prune", "1")["count"] == 2
    assert read(first)["pruned"] and read(first)["prompt"] == "" and read(first)["result"] == ""
    assert not read(second)["pruned"] and read(second)["result"] == "echo second"
    assert not call("read", first, "--events")["events"]
    assert call("wait", first, "--result", code=3)["error"]["code"] == "history_pruned"
    call("read", first, "--packet", code=1)
    kill()
    assert call("send", a, "--key", "one", "secret body")["ref"] == first
    assert call("send", a, "--key", "one", "changed", code=2)["error"]["code"] == "key_conflict"
    assert call(*notice, sender=a) == posted
    assert call("stop", a, "--prune", "1")["count"] == 0
    # Pruning never erases the evidence required to reconcile interrupted work.
    call("send", a, "--resume")
    uncertain = send(a, "hold")
    queued = send(a, "unclaimed")
    kill()
    assert call("stop", a, "--prune", "0")["count"] == 1
    assert read(uncertain)["status"] == "uncertain" and read(uncertain)["prompt"] == "hold"
    assert read(queued)["status"] == "queued" and read(queued)["prompt"] == "unclaimed"
    assert call("read", a, "--queue")["refs"] == [queued]
    print("backpressure, dormant mailboxes, notifications and bounded cleanup passed")


def pi_upgrades(path, installed):
    marker = b"\n// Installed by pai v1 sha256="
    body, checksum = installed.rsplit(marker, 1)
    assert checksum == hashlib.sha256(body).hexdigest().encode() + b"\n"
    # The original 0.5.0 installer emitted the raw extension.
    previous = b"// example earlier version\n"
    signed = previous + marker + hashlib.sha256(previous).hexdigest().encode() + b"\n"
    for old in (body, signed):
        path.write_bytes(old)
        assert call("install", "pi", "--dry-run")["targets"][0]["bridge_status"] == "would_update"
        assert path.read_bytes() == old
        assert call("install", "pi")["targets"][0]["bridge_status"] == "updated"
        assert path.read_bytes() == installed
        path.write_bytes(old)
        assert call("uninstall", "pi")["targets"][0]["bridge_status"] == "removed"
        assert not path.exists()
        call("install", "pi")
    for modified in (body + b"// user edit", b"// user edit\n" + installed, previous):
        path.write_bytes(modified)
        for action in ("install", "uninstall"):
            assert call(action, "pi", code=1)["targets"][0]["bridge_status"] == "conflict"
            assert path.read_bytes() == modified
    path.write_bytes(installed)
    call("install", "pi")


def config_roots():
    # Simulate macOS /tmp (a symlink) even in a Linux sandbox.
    physical = root / "physical"
    physical.mkdir(mode=0o700)
    alias = root / "alias"
    alias.symlink_to(physical, target_is_directory=True)
    previous = env.copy()
    try:
        for key, target in [("CLAUDE_CONFIG_DIR", "claude"), ("CODEX_HOME", "codex")]:
            for suffix, subdir in [("", alias), ("///", alias / "tool")]:
                env.update(HOME=str(alias) + suffix)
                env[key] = str(subdir)
                installed = call("install", target)["targets"][0]
                assert Path(installed["bridge_path"]).exists()
                call("uninstall", target)
                assert not Path(installed["bridge_path"]).exists()
            (physical / target).symlink_to(physical / "tool", target_is_directory=True)
            env[key] = str(alias / target)
            call("install", target, code=1)
        # A sibling with the same name prefix is outside the trusted root.
        env.update(HOME=str(alias), CODEX_HOME=str(alias) + "-other")
        Path(env["CODEX_HOME"]).symlink_to(physical, target_is_directory=True)
        call("install", "codex", code=1)
    finally:
        env.clear()
        env.update(previous)


def large_observations():
    limit = 4 * 1024 * 1024
    accepted = []
    for i, size in enumerate((65536, 65537, 1048576, limit, limit + 1)):
        name = "claude" if i % 2 else "codex"
        # Put the important fields after the answer and include nested
        # lookalikes that must be skipped by the metadata decoder.
        payload = json.dumps(
            {
                "last_assistant_message": "!",
                "nested": {"cwd": "/", "session_id": "bad"},
                "cwd": str(project.resolve()),
                "session_id": "private-test-" + str(i),
                "hook_event_name": "Stop",
            }
        ).encode()
        body = payload.replace(b"!", b"private-body" + b"x" * (size - len(payload) - 11), 1)
        assert len(body) == size
        response = subprocess.run(
            [pai, "hook", "ingest", name, "Stop"],
            cwd=project,
            env=env,
            input=body,
            capture_output=True,
            check=False,
            timeout=6,
        )
        assert not response.returncode and not response.stdout and not response.stderr
        if size <= limit:
            accepted.append(name)
    page = call("wait", "--project", "--event", "native.stopped", "--timeout", "2")
    assert [e["detail"] for e in page["events"]] == accepted
    assert len({e["id"] for e in page["events"]}) == len(accepted)
    assert "private-" not in json.dumps(page)
    assert all(b"private-" not in f.read_bytes() for f in state.glob("pai.db*"))
    print("observer sizes at 64 KiB, 1 MiB and 4 MiB, metadata isolation and over-limit drop passed")


def agy_observations(config):
    # AGY runs hooks from the directory containing hooks.json.
    local = project / ".agents"
    local.mkdir()
    workspace = str(project.resolve())

    def ingest(directory, ident, roots, event="SessionStart", harness="agy"):
        body = {
            "cwd": workspace,
            "conversationId": ident,
            "hookEventName": event,
            "workspacePaths": roots,
            "session_id": ident,
            "hook_event_name": event,
        }
        r = subprocess.run(
            [pai, "hook", "ingest", harness, event],
            cwd=directory,
            env=env,
            input=json.dumps(body),
            text=True,
            capture_output=True,
            check=False,
            timeout=6,
        )
        assert not r.returncode and not r.stdout and not r.stderr

    count = len(call("ls", "--external")["external"])
    ingest(local, "real", [workspace])
    observed = call("ls", "--external")["external"]
    assert len(observed) == count + 1
    ingest(config, "real", [workspace], "Stop")
    ingest(local, "different", [str(root)])
    ingest(config, "missing", [])
    ingest(root, "unrelated", [workspace])
    ingest(local, "other", [workspace], harness="claude")
    local.rmdir()
    local.symlink_to(root, target_is_directory=True)
    ingest(root, "link", [workspace])
    local.unlink()
    final = call("ls", "--external")["external"]
    assert {e["id"] for e in observed} == {e["id"] for e in final}
    assert len([e for e in final if e["harness"] == "agy" and e["last_event"] == "native.stopped"]) == 1
    assert not call("ls", "--external", cwd=config)["external"]
    print("AGY project and user hook directories, workspace identity and isolation passed")


def zsh_install():
    from shutil import which

    home = root / "zsh home"
    home.mkdir()
    path = root / "zsh tools"
    path.mkdir()
    zsh = which("zsh")
    assert zsh is not None, "Zsh must be on PATH for the integration tests"
    (path / "zsh").symlink_to(zsh)
    (path / "pai").symlink_to(pai)
    previous = env.copy()
    env.update(HOME=str(home), PATH=str(path))
    for key in ("CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR", "CODEX_HOME", "XDG_CONFIG_HOME", "ZDOTDIR"):
        env.pop(key, None)
    try:
        rc = home / ".zshrc"
        assert not call("install", "skill", "--all")["targets"]
        assert "zsh" not in {t["target"] for t in call("install", "skill", "--list")["targets"]}
        call("install", "skill", "zsh", code=2)
        call("install", "zsh", sender="untrusted", code=1)
        (row,) = call("install", "--all", "--dry-run")["targets"]
        assert row["target"] == "zsh" and row["status"] == "would_install"
        assert row["path"] == str(rc) and not rc.exists()
        call("install", "--all")
        owned = rc.read_bytes()
        assert owned.count(b"# >>> pai zsh ") == 1
        assert call("install", "zsh")["targets"][0]["status"] == "installed"
        assert rc.read_bytes() == owned and not state.exists()
        # Keep startup independent of system-wide Zsh files that reset PATH.
        (home / ".zshenv").write_text('export PATH="$TEST_BIN"\n')
        cmd = "whence -w pai >&2; [[ $functions[pai] == *zsocket* ]] && pai --json --version"
        shell = subprocess.run(
            [zsh, "-dic", cmd],
            cwd=project,
            env={**env, "TEST_BIN": str(path)},
            timeout=5,
            capture_output=True,
            check=False,
        )
        assert shell.returncode == 0, (shell.stderr, shell.stdout[:200])
        assert json.loads(shell.stdout)["schema_version"] == 1
        call("uninstall", "skill", "--all")
        assert rc.read_bytes() == owned
        env["PATH"] = ""
        call("uninstall", "--all")
        assert not rc.exists()
        env["PATH"] = str(path)
        env["ZDOTDIR"] = str(home / "custom config")
        rc = Path(env["ZDOTDIR"]) / ".zshrc"
        rc.parent.mkdir()
        for original in (b"", b"export BEFORE=1", b"# my config\n"):
            rc.write_bytes(original)
            rc.chmod(0o640)
            call("install", "zsh")
            assert rc.read_bytes().startswith(original) and not (home / ".zshrc").exists()
            call("uninstall", "zsh")
            assert rc.read_bytes() == original and rc.stat().st_mode & 0o777 == 0o640
        call("install", "zsh")
        with rc.open("ab") as f:
            f.write(b"export AFTER=2\n")
        call("uninstall", "zsh")
        assert rc.read_bytes() == b"# my config\nexport AFTER=2\n"
        manual = b'eval "$(pai --shell zsh)"\n'
        rc.write_bytes(manual)
        for op in ("install", "uninstall"):
            assert call(op, "zsh")["targets"][0]["status"] == "manual"
            assert rc.read_bytes() == manual
        for broken in (owned.replace(b"zsocket", b"edited"), owned * 2, owned[:-10], b"bad\0data"):
            rc.write_bytes(broken)
            for op in ("install", "uninstall"):
                call(op, "zsh", code=1)
                assert rc.read_bytes() == broken
        rc.unlink()
        rc.symlink_to(home / "unowned")
        call("install", "zsh", code=1)
        assert rc.is_symlink() and not rc.exists()
        rc.unlink()
        rc.symlink_to("/nix/store/example-home-manager-files/.config/zsh/.zshrc")
        for op in ("install", "uninstall"):
            rows = call(op, "--all")["targets"]
            assert next(r for r in rows if r["target"] == "zsh")["status"] == "managed"
            assert rc.is_symlink()
        print("Zsh startup, automatic install, managed configs and exact rollback passed")
    finally:
        env.clear()
        env.update(previous)


def integrations():
    home = root / "integrations"
    home.mkdir()
    path = root / "mock-bin"
    path.mkdir()
    for name in ("claude", "pi", "agy", "codex", "fx", "grok", "copilot", "kiro-cli", "opencode", "muse"):
        (path / name).symlink_to(sys.executable)
    previous = env.copy()
    for key in ("CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR", "CODEX_HOME", "XDG_CONFIG_HOME", "ZDOTDIR"):
        env.pop(key, None)
    env.update(HOME=str(home), PATH=str(path))
    try:
        call("install", "--all", sender="untrusted", code=1)
        call("install", "integrations", "pi", "unknown", code=2)
        dry = call("install", "--all", "--dry-run")["targets"]
        assert len(dry) == 10 and all(r["detected"] and not r["shared"] for r in dry)
        assert not list(home.iterdir()) and not state.exists()
        settings = home / ".claude" / "settings.json"
        settings.parent.mkdir(mode=0o700)
        original = """{
  "hooks" : { "Stop": [ {"hooks":[{"type":"command","command":"keep"}]} ], "SessionEnd": [] },
  "custom": [1.000000000000000001, true, {"雪":"雪"}]
}
"""
        settings.write_text(original)
        settings.chmod(0o640)
        ordered = call("install", "integrations", "--all")["targets"]
        assert len(ordered) == 10
        bridges = {
            r["target"]: Path(r["bridge_path"]) for r in ordered if r["bridge_status"] != "unsupported"
        }
        assert set(bridges) == {"agy", "claude", "codex", "fx", "grok", "copilot", "pi"}
        before = {name: f.read_bytes() for name, f in bridges.items()}
        codex = bridges["codex"]
        hooks = json.loads(before["codex"])["hooks"]
        assert hooks["SessionEnd"][-1]["hooks"][0]["timeout"] == 3
        assert hooks["Stop"][-1]["hooks"][0]["timeout"] == 4
        legacy = before["codex"].replace(b'"timeout":3', b'"timeout":4')
        codex.write_bytes(legacy)
        assert call("install", "codex", "--dry-run")["targets"][0]["bridge_status"] == "would_update"
        assert codex.read_bytes() == legacy
        call("install", "codex")
        assert codex.read_bytes() == before["codex"]
        edited = before["codex"].replace(b'"timeout":3', b'"timeout":2')
        codex.write_bytes(edited)
        call("install", "codex", code=1)
        call("uninstall", "codex", code=1)
        assert codex.read_bytes() == edited
        codex.write_bytes(legacy)
        call("uninstall", "codex")
        assert not codex.exists()
        call("install", "codex")
        assert len(json.loads(settings.read_text())["hooks"]["Stop"]) == 2
        call("install", "--all")
        assert all(f.read_bytes() == before[n] for n, f in bridges.items())
        assert "1.000000000000000001" in settings.read_text()
        pi_upgrades(bridges["pi"], before["pi"])
        config_roots()
        assert not state.exists()
        # Replay the installed command lines as the actual harness would.
        import shlex

        for name in bridges:
            if name == "pi":
                assert b"agent_settled" in before[name]
                cmd = ["pai", "hook", "ingest", "pi", "SessionStart"]
            else:
                conf = json.loads(before[name])
                hooks = conf["pai-v1" if name == "agy" else "hooks"]
                group = hooks["sessionStart" if name == "copilot" else "SessionStart"][-1]
                entry = group if name in ("agy", "copilot") else group["hooks"][0]
                cmd = shlex.split(entry.get("bash", entry.get("command")))
            assert cmd[:4] == ["pai", "hook", "ingest", name]
            body = {
                "cwd": str(project.resolve()),
                "session_id": "private-native",
                "hook_event_name": "SessionStart",
                "transcript_path": "private-body",
                "last_assistant_message": "private-body",
            }
            if name in ("agy", "grok", "copilot"):
                body["conversationId" if name == "agy" else "sessionId"] = body.pop("session_id")
                body["hookEventName"] = body.pop("hook_event_name")
            for sender, directory in (("controlled", project), ("", root), ("", project)):
                r = subprocess.run(
                    [pai, *cmd[1:]],
                    cwd=directory,
                    env={**env, "PAI_SESSION": sender},
                    input=json.dumps(body),
                    text=True,
                    capture_output=True,
                    check=False,
                    timeout=6,
                )
                assert r.returncode == 0 and not r.stdout and not r.stderr
        external = call("ls", "--external")["external"]
        assert {e["harness"] for e in external} == set(bridges) and len(external) == 7
        assert not call("ls")["sessions"] and not call("ls", "--external", cwd=root)["external"]
        page = call("wait", "--project", "--event", "native.started", "--timeout", "2")
        assert len(page["events"]) == 7 and "private-" not in json.dumps(page)
        assert all(b"private-" not in f.read_bytes() for f in state.glob("pai.db*"))
        call("send", external[0]["id"], "forbidden", code=3)
        kill()
        assert call("ls", "--external")["external"] == external
        large_observations()
        agy_observations(bridges["agy"].parent)
        # Preserve an unrelated edit made after installation.
        edited = json.loads(bridges["codex"].read_text())
        edited["extra"] = [42]
        bridges["codex"].write_text(json.dumps(edited))
        env["PATH"] = ""
        call("uninstall", "--all", "--dry-run")
        call("uninstall", "--all")
        assert json.loads(bridges["codex"].read_text()) == {"extra": [42]}
        assert settings.read_text() == original, settings.read_text()
        assert settings.stat().st_mode & 0o777 == 0o640
        assert all(not f.exists() for n, f in bridges.items() if n not in ("claude", "codex"))
        assert all(not Path(row["path"]).exists() for row in ordered)
        for invalid in ('{"hooks": {}, "hooks": {}}', '{"hooks": {"Stop": null}}', "// comment", "[1]"):
            settings.write_text(invalid)
            call("install", "claude", code=1)
            assert settings.read_text() == invalid
        settings.write_bytes(before["claude"].replace(b'"timeout":4', b'"timeout":20'))
        call("uninstall", "claude", code=1)
        assert b'"timeout":20' in settings.read_bytes()
        settings.write_text(original)
        settings.chmod(0o400)
        call("install", "claude", code=1)
        assert settings.read_text() == original
        settings.unlink()
        settings.symlink_to(bridges["codex"])
        call("install", "claude", code=1)
        assert json.loads(bridges["codex"].read_text()) == {"extra": [42]}
        print("detected integrations, safe config round trip, passive observations and isolation passed")
    finally:
        env.clear()
        env.update(previous)


def hooks():
    sid = new()
    log = project / "hook-output"
    script = project / "watch"
    slow = project / "slow"

    def write(file, body):
        file.write_text(f"#!{sys.executable}\n" + body)
        file.chmod(0o700)

    write(
        script,
        """import os, sys, subprocess, json
event = json.load(sys.stdin)
assert set(event) == {'seq','at','event','id','turn','ref','schema_version'}
assert os.environ['PAI_EVENT_SEQ'] == event['seq']
assert 'TEST_PAI' not in os.environ
assert subprocess.run(['pai','send',event['id'],'recursive']).returncode == 1
assert subprocess.run(['pai','read',event['ref']]).returncode == 0
with open("hook-output", "a") as f:
    print(event["ref"], file=f)
""",
    )
    write(slow, "import time; time.sleep(8)")
    add = ("hook", "add", "turn.completed", "./watch")
    call(*add, sender=sid, code=1)
    call("hook", "add", "completed", "./watch", code=2)
    hook = call(*add)["id"]
    assert call(*add)["id"] == hook
    assert not call("hook", "ls", cwd=root)["hooks"]
    timeout = call("hook", "add", "turn.completed", "./slow", "--timeout", "1")["id"]

    def status(key, expected):
        for _ in range(120):
            item = next(x for x in call("hook", "ls")["hooks"] if x["id"] == key)
            if item["state"] == expected and item["pending"] == "0":
                return item
            time.sleep(0.025)
        raise AssertionError(item)

    def forbidden(key, outcome, offset=0, pending=()):
        db = sqlite3.connect(state / "pai.db")
        try:
            db.executemany("insert into outbox(hook,seq) values(?,?)", [(key, seq) for seq in pending])
            db.execute("update hooks set state=?,seq=seq+? where id=?", (outcome, offset, key))
        except sqlite3.IntegrityError as exc:
            assert "invalid hook transition" in str(exc)
        else:
            raise AssertionError((key, outcome, offset))
        finally:
            db.rollback()
            db.close()

    forbidden(hook, "ok")
    forbidden(hook, "running", 1)
    forbidden(hook, "running", 2, pending=(1, 2))
    forbidden(hook, None)
    refs = [send(sid, "secret body") for _ in range(2)]
    wait(refs[-1])
    status(hook, "ok")
    forbidden(hook, "failed")
    forbidden(hook, "running")
    assert log.read_text().splitlines() == refs
    assert status(timeout, "timeout")["failure_seq"] != "0"
    call("hook", "remove", timeout)
    write(script, 'open("changed", "w").close()')
    wait(send(sid, "another"))
    status(hook, "failed")
    assert not (project / "changed").exists()
    call("hook", "remove", hook)
    # An interrupted delivery may have had a side effect. Pending events on
    # a different hook still drain after restart.
    write(script, 'open("recovered","a").write("x")')
    armed = call("hook", "add", "session.closed", "./watch")["id"]
    write(slow, "import time; time.sleep(0.6)")
    interrupted = call("hook", "add", "message.received", "./slow")["id"]
    call("send", sid, "--notify", "wake")
    status(interrupted, "running")
    kill()
    status(interrupted, "uncertain")
    forbidden(interrupted, "ready")
    status(armed, "ok")
    assert (project / "recovered").read_text() == "x"
    call("hook", "remove", armed)
    call("hook", "remove", interrupted)
    assert not call("hook", "ls")["hooks"]
    print("ordered asynchronous hooks, timeouts, script changes, recovery and recursion guards passed")


def agy_usage():
    script = Path(__file__).resolve().parents[1] / "scripts" / "agy-usage.py"
    reconcile = runpy.run_path(str(script))["reconcile"]
    path = root / "transcript_full.jsonl"
    prompt = {"type": "USER_INPUT", "content": "<USER_REQUEST>\nreview\n</USER_REQUEST>\nprivate notes"}
    other = {"type": "USER_INPUT", "content": "<USER_REQUEST>\nother\n</USER_REQUEST>"}
    sample = {
        "type": "PLANNER_RESPONSE",
        "step_index": 1,
        "status": "DONE",
        "input_tokens": 40,
        "output_tokens": 4,
        "cache_read_tokens": 30,
        "thinking": "PRIVATE",
        "content": "verified",
    }

    def write(rows):
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))

    write([other, sample, prompt, sample, dict(sample, step_index=2), other, sample])
    counters, final = reconcile(path, "review", "Starting work...verified")
    assert final == "verified"
    assert counters == {
        "scope": "turn",
        "source": "agy_transcript",
        "reports": 2,
        "input_tokens": 80,
        "output_tokens": 8,
        "cache_read_tokens": 60,
    }
    for rows in (
        [prompt, sample, prompt, sample],
        [prompt, sample, sample],
        [prompt, dict(sample, content="still working")],
        [prompt, dict(sample, tool_calls=["not done"])],
        [prompt, dict(sample, input_tokens=None)],
        [prompt, dict(sample, output_tokens=-1)],
        [other, sample],
    ):
        write(rows)
        try:
            reconcile(path, "review", "verified")
        except ValueError:
            continue
        raise AssertionError("unexpected agy usage estimate")
    print("agy native counter isolation, ambiguous requests and incomplete data passed")


def collection():
    assert call("ls", "--checkpoint")["cursor"] == "0"
    assert "--brief" in call("wait", "--help")["usage"]
    flags = ("--group", "review", "--name", "batch-a", "--key", "a", "--objective", "Review")
    a = new("", *flags)
    assert new("", *flags) == a
    assert (
        call("new", "--group", "other", *flags[2:], "--", sys.executable, agent, "", code=2)["error"]["code"]
        == "key_conflict"
    )
    b = new("v2", "--group", "review", "--model", "large", "--effort", "high")
    c = new()
    first = send(a, "🛰️" * 400)
    second = send(b, "final only")
    wait(first)
    wait(second)
    batch = call("wait", first, second, "@batch-a", "--all", "--brief")
    assert batch["remaining"] == 0 and len(batch["items"]) == 2
    x, y = batch["items"]
    assert {"schema_version": 1, **x} == call("read", first, "--brief")
    assert x["truncated"] and x["projection"] == "excerpt" and len(x["brief"].encode()) <= 1024
    assert x["brief"].startswith("echo 🛰️") and x["brief"].endswith("🛰️") and "�" not in x["brief"]
    assert y["brief"] == "final only" and y["projection"] == "last_message" and not y["truncated"]
    assert call("wait", second, "--result")["result"] == "one final only"
    assert call("wait", second, "--brief") == {"schema_version": 1, **y}
    assert call("read", b, "--brief") == {"schema_version": 1, **y}
    stats = call("read", "@batch-a", second, c, "--progress")["items"]
    assert [t["id"] for t in stats] == [a, b, c] and stats[2]["progress"] is None
    assert stats[1]["model"] == "large" and stats[1]["effort"] == "high"
    caps = call("read", b, "--capabilities")
    assert caps["model"] == "large" and caps["effort"] == "high"
    assert call("ls", "--group", "review", "--summary")["summary"]["total"] == 2
    snap = call("ls", "--group", "review", "--checkpoint")
    assert [s["ref"] for s in snap["checkpoint"]] == [second, first]
    assert "final only" not in json.dumps(snap) and not snap["truncated"]
    assert not call("ls", "--siblings", c, "--checkpoint")["checkpoint"]
    assert call("ls", "--checkpoint", cwd=root)["cursor"] == "0"
    assert call("ls", "--group", "no-such-label", "--checkpoint")["cursor"] == "0"
    assert call("ls", "--group", "review", cwd=root)["sessions"] == []
    call("read", a, second, "--progress", cwd=root, code=3)
    call("read", a, b + ":" + first.split(":")[1], "--progress", code=3)
    call("read", a, *([b] * 64), "--progress", code=2)
    for args in [
        ("read", a, b, "--brief"),
        ("read", first, "--grep", "x", "--before", "5"),
        ("wait", first, "--ready", "--result"),
        ("wait", first, "--all", "--ready"),
        ("ls", "--external", "--group", "review"),
        ("ls", "--group", "bad group"),
        ("ls", "--group", "--summary"),
        ("ls", "--installed", "--group", "wrong"),
    ]:
        call(*args, code=2)

    marked = send(c, "marked")
    compact = call("wait", marked, "--brief")
    assert compact["projection"] == "marked" and compact["brief"] == "Verified"
    assert read(marked)["result"] == "Investigating...[[pai-final]]\nVerified"
    other = send(c, "outside")
    wait(other)
    active = send(a, "hold")
    follow = send(a, "later")
    assert call("wait", first, active, "--ready")["remaining"] == 1
    call("wait", first, active, "--all", "--timeout", "1", code=4)
    snap2 = call("ls", "--group", "review", "--checkpoint")["checkpoint"][0]
    assert snap2["active_ref"] == active and snap2["ref"] == follow and snap2["turn_status"] == "queued"
    call("stop", active)
    outcomes = call("wait", active, follow, "--all", "--brief")["items"]
    assert outcomes[0]["error"]["code"] == "turn_cancelled" and outcomes[1]["brief"] == "echo later"
    events = call(
        "wait", "--group", "review", "--after", snap["cursor"], "--event", "completed", "--timeout", "2"
    )
    assert {e["id"] for e in events["events"]} == {a}
    assert not call("read", first, "--grep", "later", "--field", "result")["matches"]
    permission = send(a, "permission")
    after = send(a, "after")
    ticket = call("wait", second, after, "--all", "--brief", sender=b, code=6)
    assert ticket["ref"] == permission and ticket["requested_ref"] == after and "request" not in ticket
    call("send", a, "--select", ticket["ticket"], "reject_once")
    assert call("wait", after, second, "--all")["remaining"] == 0
    call("stop", a, "--close")
    call("stop", a, "--prune", "1")
    call("wait", first, "--brief", code=3)
    assert call("wait", first, second, "--all", "--brief")["items"][0]["pruned"]

    # Selecting a prepared checkout changes both the physical cwd and receipt scope.
    ws = ("--workspace", str(root))
    worker = call(*ws, "new", "--prompt", "isolated", "--", sys.executable, agent)
    assert call(*ws, "wait", worker["ref"], "--brief")["brief"] == "echo isolated"
    call("read", worker["ref"], code=3)
    call("read", b, worker["ref"], "--progress", code=3)
    call(*ws, "ls", sender=b, code=2)
    call(*ws, "stop", worker["id"], "--close")
    print("bounded collection, UTF-8, progress, group cursors, recovery and workspace scope passed")


def reports():
    parent = new()
    flags = ("new", "--key", "r1", "--report", "--prompt", "child", "--", sys.executable, agent)
    call(*flags, code=2)
    call(*flags, sender=parent, code=2)
    origin = send(parent, "permission")
    ticket = wait(origin, 6)
    child = call(*flags, sender=parent)
    assert call(*flags, sender=parent)["ref"] == child["ref"]
    call(*[v for v in flags if v != "--report"], sender=parent, code=2)
    wait(child["ref"])
    # An unrelated queued cancellation must not erase the live subscription.
    unrelated = send(parent, "unrelated")
    call("stop", unrelated)
    wait(unrelated, 5)
    assert not call("read", parent, "--queue")["refs"]
    call("send", parent, "--select", ticket["ticket"], "allow_once")
    wait(origin)
    page = call("wait", child["id"], "--after", "0", "--event", "turn.reported", "--timeout", "3")
    ref = page["events"][0]["detail"]
    wait(ref)
    received = read(ref)
    assert received["sender"] == child["id"] and "echo child" in received["prompt"]
    assert child["ref"] in received["prompt"]
    assert call(*flags, sender=parent)["ref"] == child["ref"]
    assert len(call("read", parent, "--limit", "20")["turns"]) == 3
    # A cancelled assignment or startup rejection must not start inference.
    second = send(parent, "permission")
    blocker = wait(second, 6)
    failed = call(
        "new",
        "--report",
        "--prompt",
        "cannot run",
        "--",
        sys.executable,
        agent,
        "authentication",
        sender=parent,
        code=1,
    )
    assert failed["error"]["code"] == "auth_required"
    session = next(s for s in call("ls", "--checkpoint")["checkpoint"] if s["id"] == failed["id"])
    assert session["error"] == failed["error"] and session["reason"]
    for extra in (["--async"], []):
        attempt = call(
            "new",
            *extra,
            "--report",
            "--prompt",
            "hold",
            "--",
            sys.executable,
            agent,
            "unopened" if extra else "",
            sender=parent,
        )
        call("stop", attempt["ref"])
        wait(attempt["ref"], 5)
    call("send", parent, "--select", blocker["ticket"], "allow_once")
    wait(second)
    assert call("read", parent)["turns"][0]["ref"] == second
    stopped = send(parent, "hold")
    orphan = call("new", "--report", "--prompt", "hold", "--", sys.executable, agent, sender=parent)
    call("stop", stopped)
    wait(stopped, 5)
    call("stop", orphan["ref"])
    wait(orphan["ref"], 5)
    assert call("read", parent)["turns"][0]["ref"] == stopped
    # An unacknowledged parent launch must never cause a second paid turn on recovery.
    active = send(parent, "hold")
    pending = call("new", "--report", "--prompt", "done first", "--", sys.executable, agent, sender=parent)
    wait(pending["ref"])
    kill()
    assert wait(active, 5)["status"] == "uncertain"
    call("send", parent, "--resume")
    assert read(active)["status"] == "uncertain"
    assert call("read", parent)["turns"][0]["ref"] == active
    print("opt-in completion delivery, idempotence, deferred dispatch and cancellation passed")


def idle_report():
    state.mkdir(mode=0o700)
    (state / "limits.json").write_text('{"idle_seconds":1}')
    parent = new()
    origin = send(parent, "permission")
    approve = wait(origin, 6)
    child = call("new", "--report", "--prompt", "permission", "--", sys.executable, agent, sender=parent)
    ticket = wait(child["ref"], 6)
    call("send", parent, "--select", approve["ticket"], "allow_once")
    wait(origin)
    # Wait past the idle deadline using a real event subscription.
    call("wait", parent, "--event", "session.closed", "--timeout", "2", code=4)
    call("send", child["id"], "--select", ticket["ticket"], "reject_once")
    delivered = call("wait", child["id"], "--event", "turn.reported", "--timeout", "3")
    wait(delivered["events"][0]["detail"])
    call("wait", parent, "--event", "session.closed", "--timeout", "4")
    print("pending reports defer idle release and restore it after delivery")


def wait_graph():
    a, b, c, d = [new() for _ in range(4)]
    aa, bb, cc, dd = [send(s, "hold") for s in (a, b, c, d)]

    # Admit blockers in order on the actual IPC path. A second connection
    # behind each request serves as an accept barrier, without timing sleeps.
    def blocked(sender, *refs):
        sock = socket.socket(socket.AF_UNIX)
        sock.settimeout(5)
        here = Path.cwd()
        try:
            os.chdir(state)
            sock.connect("pai.sock")
        finally:
            os.chdir(here)
        request = {
            "cmd": "5/wait",
            "cwd": str(project.resolve()),
            "sender": sender,
            "args": refs,
            "timeout": 8,
            "limit": 1,
        }
        sock.sendall(json.dumps(request).encode() + b"\n")
        call("ls")
        return sock

    def cancelled(sock, ref):
        line = sock.makefile("rb").readline()
        assert line[:1] == b"5" and json.loads(line[1:])["ref"] == ref, line

    def cycle(sender, *refs):
        result = call("wait", *refs, "--timeout", "2", sender=sender, code=1)
        assert result["error"]["code"] == "wait_cycle"

    cycle(a, aa)
    cycle(a, aa, dd, "--all")
    with blocked(b, aa):
        cycle(a, bb, cc, "--all")
    queued = send(a, "queued behind A")
    with blocked(a, bb, cc) as first, blocked(b, aa) as second:
        cycle(c, aa)
        cycle(c, bb)
        cycle(c, queued)
        cycle(c, aa, bb)
        # D is independent. Either target can wake C, so this must be allowed.
        with blocked(c, aa, dd) as third:
            cycle(d, bb)
            call("stop", dd)
            cancelled(third, dd)
        # The original graph breaks once C finishes.
        call("stop", cc)
        cancelled(first, cc)
        call("stop", aa)
        cancelled(second, aa)
    wait(queued)
    # A request that outlives its caller cannot block the next turn.
    previous = send(a, "hold")
    with blocked(a, bb) as orphan:
        call("stop", previous)
        wait(previous, 5)
        current = send(a, "hold")
        with blocked(b, current) as valid:
            cycle(a, bb)
            call("stop", current)
            cancelled(valid, current)
        call("stop", bb)
        cancelled(orphan, bb)
    print("closed wait-any cycles, queued dependencies, independent exits and stale callers passed")


def launch_pressure():
    # Limit only the private daemon and its children. Pipe allocation
    # eventually fails after reservation and before an agent can start.
    def narrow():
        resource.setrlimit(resource.RLIMIT_NOFILE, (40, 40))

    subprocess.run(
        [pai, "ls"], cwd=project, env={**env, "PAI_SESSION": ""}, preexec_fn=narrow, check=True, timeout=5
    )
    for i in range(24):
        args = ("new", "--async", "--key", str(i), "--prompt", "go", "--", sys.executable, agent)
        p = subprocess.run(
            [pai, "--json", *args],
            cwd=project,
            env={**env, "PAI_SESSION": ""},
            capture_output=True,
            check=False,
            timeout=5,
        )
        receipt = json.loads(p.stdout)
        if p.returncode:
            assert p.returncode == 1 and receipt["error"]["code"] == "launch_failed", receipt
            assert call(*args, code=1) == receipt
            assert wait(receipt["ref"], 5)["error"]["code"] == "launch_failed"
            return
        wait(receipt["ref"])
    raise AssertionError("daemon did not reach descriptor limit")


def automation():
    commands, replies = [
        json.loads(subprocess.check_output([pai, "--schema", name])) for name in ("commands", "jsonl")
    ]
    conflicts = [
        {"cmd": "new", "harness": "agy", "async": True},
        {"cmd": "wait", "refs": [""]},
        {"cmd": "wait", "refs": ["mini/id"]},
        {"cmd": "wait", "refs": ["--project"]},
        {"cmd": "wait", "children": True, "project": True},
        {"cmd": "wait", "refs": ["abc"], "commands": True, "result": True},
        *(
            dict(cmd="ls", summary=True, **{mode: True})
            for mode in ("health", "installed", "harnesses", "external")
        ),
        {"cmd": "ls", "id": "abc"},
        {"cmd": "ls", "children": True, "siblings": True},
        {"cmd": "new", "harness": "agy", "from": "abc"},
        {"cmd": "new", "harness": "codex", "fork": "abc:1"},
    ]
    for argv in (
        ("ls", "--children", "--siblings"),
        ("wait", "--children", "--project"),
        ("wait", "abc", "--commands", "--result"),
    ):
        call(*argv, code=2)
    assert not (state / "daemon.lock").exists()
    for schema_doc in (commands, replies):
        Draft202012Validator.check_schema(schema_doc)
    requests = Draft202012Validator(commands)
    responses = Draft202012Validator(replies)
    for bad in conflicts:
        assert not requests.is_valid(bad), bad
    for bad in (
        {"cmd": "hook"},
        {"cmd": "read", "refs": ["x"], "brief": True},
        {"cmd": "read", "id": "x", "field": "result"},
        {"cmd": "wait", "refs": ["x"], "all": True, "result": True},
        {"cmd": "read", "id": "x", "limit": 21},
        {"cmd": "send", "id": "x"},
        {"cmd": "send", "id": "x", "message": "x", "compact": True},
        {"cmd": "ls", "sender": "x"},
        {"cmd": "read", "project": True},
    ):
        assert not requests.is_valid(bad), bad

    def batch(rows, *, sender="", tail=b""):
        wire = bytearray()
        for row, code in rows:
            if isinstance(row, dict) and code != 2:
                requests.validate(row)
            wire.extend((row if isinstance(row, bytes) else json.dumps(row).encode()) + b"\n")
        proc = subprocess.run(
            [pai, "--jsonl"],
            cwd=project,
            env={**env, "PAI_SESSION": sender},
            input=wire + tail,
            capture_output=True,
            check=False,
            timeout=12,
        )
        assert proc.returncode == 0, (proc.returncode, proc.stderr[:300])
        out = [json.loads(line) for line in proc.stdout.split(b"\n")[:-1]]
        if tail:
            assert out.pop()["exit_code"] == 2
        assert len(out) == len(rows)
        for record, (row, code) in zip(out, rows):
            responses.validate(record)
            validator.validate(record["response"])
            assert record["exit_code"] == code, (str(row)[:150], str(record)[:300])
            if isinstance(row, dict) and isinstance(row.get("tag", ""), str):
                assert row.get("tag", "") == record["tag"]
        return [item["response"] for item in out]

    batch([(row, 2) for row in conflicts])
    assert not (state / "daemon.lock").exists()
    empty = {"total": 0, "queued": 0, "latest": {}, "status": {}}
    assert batch([({"cmd": "ls", "summary": True}, 0)])[0]["summary"] == empty
    launch = [sys.executable, agent]
    # An indefinitely blocked initialize must not block admitting the
    # next job on this very same stream. No timing-based assertions.
    slow = {"cmd": "new", "argv": [*launch, "unopened"], "async": True, "key": "slow", "prompt": "never run"}
    quick = {**slow, "argv": launch, "key": "quick", "prompt": "go"}
    waiting, running, replay = batch([(slow, 0), (quick, 0), (slow, 0)])
    assert waiting == replay and waiting["status"] == running["status"] == "accepted"
    assert "native" not in waiting and "model" not in waiting
    assert call("wait", running["ref"], "--result", "--timeout", "3")["result"] == "echo go"
    targets = [waiting["ref"], running["ref"]]
    progress, ready, preview, checkpoint = batch(
        [
            ({"cmd": "read", "refs": targets, "progress": True}, 0),
            ({"cmd": "wait", "refs": targets, "ready": True, "brief": True}, 0),
            ({"cmd": "read", "id": running["ref"], "brief": True}, 0),
            ({"cmd": "ls", "checkpoint": True}, 0),
        ]
    )
    assert [row["ref"] for row in progress["items"]] == targets
    (single,) = batch([({"cmd": "read", "refs": targets[-1:], "progress": True}, 0)])
    assert [row["ref"] for row in single["items"]] == targets[-1:]
    assert ready["remaining"] == 1 and ready["items"][0]["brief"] == preview["brief"] == "echo go"
    assert checkpoint["checkpoint"][0]["ref"] == waiting["ref"]
    assert read(waiting["ref"])["status"] == "queued"
    assert call("stop", waiting["ref"])["status"] == "cancelled"
    assert wait(waiting["ref"], 5)["status"] == "cancelled"
    assert call("new", "--key", "quick", "--prompt", "go", "--", *launch)["ref"] == running["ref"]
    assert len(call("read", running["id"], "--limit", "5")["turns"]) == 1
    assert (
        call("new", "--async", "--key", "quick", "--prompt", "edited", "--", *launch, code=2)["error"]["code"]
        == "key_conflict"
    )
    packet = call("new", "--async", "--from", running["ref"], "--", *launch)
    assert read(packet["ref"])["ref"] == packet["ref"] and wait(packet["ref"])["status"] == "done"
    bad = call("new", "--async", "--model", "missing", "--prompt", "never", "--", *launch, "options")
    assert bad["status"] == "accepted"
    assert wait(bad["ref"], 5)["error"]["code"] == "model_unsupported"
    assert not any(e["kind"] == "running" for e in call("read", bad["ref"], "--events")["events"])
    stuck = batch([({**slow, "key": "stranded"}, 0)])[0]
    kill()
    assert wait(stuck["ref"], 5)["status"] == "failed"
    assert batch([({**slow, "key": "stranded"}, 0)])[0] == stuck
    assert wait(waiting["ref"], 5)["status"] == "cancelled"
    (project / "unopened").unlink(missing_ok=True)
    create = {"cmd": "new", "argv": launch, "name": "one", "prompt": "hold", "key": "job", "tag": "held"}
    issue, held, other, receipt = batch(
        [
            ({"cmd": "new", "harness": "not-a-recipe", "tag": "missing"}, 2),
            (create, 0),
            ({"cmd": "new", "argv": launch, "name": "two", "prompt": "ready"}, 0),
            (create, 0),
        ]
    )
    assert issue["error"]["code"] == "harness_not_found" and held["ref"] == receipt["ref"]
    sid = held["id"]
    message = "--resume\n你好 $(false)"
    send_one = {"cmd": "send", "id": "@one", "key": "k1", "message": message, "tag": 'quoted"\n'}
    rows = [
        (send_one, 0),
        ({"cmd": "send", "id": "@two", "message": "-", "tag": "two"}, 0),
        ({"cmd": "wait", "refs": [held["ref"], other["ref"]], "result": True, "timeout": 2}, 0),
        ({"cmd": "read", "id": "@one", "progress": True}, 0),
        ({"cmd": "stop", "id": held["ref"]}, 0),
        ({"cmd": "wait", "refs": [held["ref"]], "timeout": 2}, 5),
        (send_one, 0),
    ]
    first, second, winner, active, _, _, duplicate = batch(rows)
    assert winner["result"] == "echo ready" and active["ref"] == held["ref"]
    assert duplicate["ref"] == first["ref"]
    refs = [first["ref"], second["ref"]]
    results = batch(
        [({"cmd": "wait", "refs": [ref], "result": True, "timeout": 2, "tag": ref}, 0) for ref in refs]
    )
    assert [r["result"] for r in results] == ["echo " + message, "echo -"]
    # Bad rows cannot change the next command's authority, workspace or arguments.
    invalid = [
        b"{",
        b'{"cmd":"ls"}{}',
        b'{"cmd":"ls","cmd":"ls"}',
        b"\xff",
        b"x" * 262145,
        {"cmd": "ls", "cwd": "/"},
        {"cmd": "ls", "sender": sid},
        {"cmd": "ls", "tag": 1},
        {"cmd": "send", "id": sid, "message": "x\0x"},
        {"cmd": "send", "id": "mini/" + sid, "message": "x"},
        {"cmd": "wait", "refs": ["--project"]},
        {"cmd": "read", "id": "@one", "events": True, "limit": 51},
        {"cmd": "stop", "id": "@one", "prune": 2**64},
        {"cmd": "read", "id": "@one", "limit": 2**64 + 1},
        {"cmd": "new", "harness": "--", "argv": launch},
        {"cmd": "new", "argv": ["./missing"]},
        {"cmd": "hook"},
        {"cmd": "install"},
        {"cmd": "send", "id": sid, "message": "x", "compact": True},
    ]
    end = batch(
        [(row, 2) for row in invalid]
        + [
            ({"cmd": "read", "id": "absent"}, 3),
            ({"cmd": "read", "project": True, "grep": "你好"}, 0),
            ({"cmd": "read", "id": "@two", "events": True, "limit": 1}, 0),
            ({"cmd": "ls", "installed": True}, 0),
        ],
        tail=json.dumps({"cmd": "send", "id": sid, "message": "truncated"}).encode(),
    )
    assert end[-3]["matches"][0]["ref"] == first["ref"] and len(end[-2]["events"]) == 1
    assert read(sid)["ref"] == first["ref"]
    child = batch([({"cmd": "new", "argv": launch, "prompt": "child"}, 0)], sender=sid)[0]
    assert child["parent"] == sid
    wait(child["ref"])
    batch([({"cmd": "ls"}, 3)], sender="outside")
    # Repeated lines must not retain file descriptors or lose framing.
    batch([({"cmd": "read", "id": "@two", "progress": True, "tag": str(i)}, 0) for i in range(300)])
    p = subprocess.run(
        [pai, "--jsonl"],
        cwd=project,
        env={**env, "PAI_HOOK": "1"},
        input=b'{"cmd":"ls"}\n',
        capture_output=True,
        check=False,
        timeout=5,
    )
    assert p.returncode == 1
    with subprocess.Popen(
        [pai, "--jsonl"], cwd=project, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as pr:
        stdin, stdout = pr.stdin, pr.stdout
        assert stdin is not None and stdout is not None

        def live():
            stdin.write(b'{"cmd":"ls"}\n')
            stdin.flush()
            return json.loads(stdout.readline())

        assert live()["exit_code"] == 0
        # An auto-started daemon must be reaped even while the stream stays open.
        kill()
        assert live()["exit_code"] == 0
        child_pid = int((state / "daemon.lock").read_text())
        kill()
        try:
            os.kill(child_pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("daemon zombie under live JSONL client")
        assert live()["exit_code"] == 0
        moved = root / "moved"
        project.rename(moved)
        project.mkdir()
        try:
            assert live()["response"]["error"]["code"] == "workspace_unavailable"
        finally:
            project.rmdir()
            moved.rename(project)
            stdin.close()
        assert pr.wait(timeout=5) == 0
    print("typed command schemas, ordered JSONL dispatch, collection, framing and identity passed")


def inspection():
    program = ("--", sys.executable, agent)
    args = ("new", "--name", "review", "--key", "first", "--prompt", "-")
    text = "🙃" * 100 + "needle" + "派" * 100
    opened = call(*args, *program, stdin=text)
    sid, first = opened["id"], opened["ref"]
    assert wait(first)["status"] == "done"
    assert call(*args, *program, stdin=text)["ref"] == first
    assert call(*args, *program, stdin="different", code=2)["error"]["code"] == "key_conflict"
    for flags in (("--from", first), ("--prompt", "again"), ("--fork", sid)):
        call("new", "--prompt", "test", *flags, *program, code=2)
    for invalid in ("", "/unsafe", "a" * 65537, "a\0b"):
        call("new", "--prompt", "-", *program, stdin=invalid, code=2)
    assert len(call("read", sid, "--limit", "20")["turns"]) == 1
    for target in (sid, first, "@review"):
        page = call("read", target, "--events")["events"]
        assert len(page) >= 3
        assert call("read", target, "--events", "--limit", "1")["events"] == page[:1]
        assert call("read", target, "--limit", "50", "--events")["events"] == page
    # A pre-limit remote CLI always sends 1 for the default page.
    request = {"cmd": "read", "cwd": str(project.resolve()), "id": sid, "mode": "--events", "limit": 1}
    legacy = subprocess.check_output(
        [pai, "--remote-v1"], env=env, cwd=project, input=json.dumps(request).encode()
    )
    assert json.loads(legacy)["events"] == call("read", sid, "--events")["events"]
    for bad in (
        ("--events", "--limit", "51"),
        ("--limit", "21"),
        ("--grep", ""),
        ("--grep", "x" * 257),
        ("--grep", "a", "--before", "0"),
        ("--before", "1"),
        ("--progress", "--limit", "1"),
    ):
        call("read", sid, *bad, code=2)
    call("read", "--project", code=2)
    assert call("read", first, "--grep", "needle", "--field", "result")["matches"][0]["field"] == "result"
    stats = call("read", first, "--progress")["progress"]
    assert stats["status"] == "done" and stats["last_event"] == "done" and stats["usage"] is None
    assert stats["prompt_bytes"] == len(text.encode()) and stats["result_bytes"] == len(text.encode()) + 5
    assert stats["run_seconds"] + stats["queue_seconds"] == stats["elapsed_seconds"]
    assert "needle" not in json.dumps(stats)
    assert not call("read", "--project", "--grep", "needle", cwd=root)["matches"]
    call("read", sid, "--grep", "needle", cwd=root, code=3)
    child = new()
    assert call("read", child, "--progress")["progress"] is None
    second = send(child, "needle2")
    wait(second)
    page = call("read", "--project", "--grep", "needle", "--limit", "1")
    assert page["matches"][0]["ref"] == second and page["truncated"]
    next_page = call("read", "--project", "--grep", "needle", "--before", page["before"])
    (match,) = next_page["matches"]
    assert not next_page["truncated"] and match["ref"] == first and match["offset_bytes"] == 400
    assert match["truncated"] and "needle" in match["excerpt"] and match["field"] == "prompt"
    assert call("read", "@review", "--grep", "echo")["matches"][0]["field"] == "result"
    assert not call("read", sid, "--grep", ".*")["matches"]
    held, queued = send(sid, "permission"), send(sid, "queued")
    ticket = wait(held, 6)["ticket"]
    live = call("read", sid, "--progress")
    assert live["ref"] == held and live["progress"]["blocked_on"] == "permission"
    assert wait(first)["status"] == "done"  # later ticket never blocks a previous result
    blocker = wait(queued, 6)
    assert blocker["ref"] == held and blocker["requested_ref"] == queued and blocker["ticket"] == ticket
    summary = call("ls", "--summary")["summary"]
    assert (
        summary["queued"] == 1 and summary["latest"]["queued"] == 1 and summary["status"]["permission"] == 1
    )
    assert live["progress"]["ticket"] == ticket and live["queued"] == "1"
    assert call("read", queued, "--progress")["progress"]["status"] == "queued"
    call("stop", held)
    wait(held, 5)
    wait(queued)
    call("stop", sid, "--close")
    call("stop", sid, "--prune", "0")
    assert call("read", sid, "--grep", "needle")["scanned"] == 0
    assert call("read", "--project", "--grep", "needle")["scanned"] == 1
    assert call("read", first, "--progress")["progress"]["pruned"]
    kill()
    assert call(*args, *program, stdin=text)["ref"] == first
    valid = call("new", "--key", "guard", "--prompt", "once", *program)
    wait(valid["ref"])
    invalid_envelope(
        cmd="6/new",
        key="guard",
        driver="acp",
        args=list(program[1:]),
        name="prompt:" + hashlib.sha256(b"once").hexdigest(),
    )
    bad = ("new", "--key", "failed", "--prompt", "once", *program, "wrong")
    failed = call(*bad, code=1)
    assert wait(failed["ref"], 5)["status"] == "failed"
    assert call(*bad, code=1)["ref"] == failed["ref"]
    # A byte-limited page can be empty even when an older match exists.
    worker = new()
    older = send(worker, "find-older")
    for _ in range(3):
        wait(send(worker, "large"))
    for target in (worker, "--project"):
        query = ("read", target, "--grep", "find-older")
        page = call(*query)
        assert page["scanned"] == 3 and page["truncated"] and not page["matches"]
        assert call(*query, "--before", page["before"])["matches"][0]["ref"] == older
    for mode in ("usage", "v2-usage"):
        worker = new(mode)
        sample = call("read", worker, "--context")
        assert sample["context"] == {"tokens": 6 if mode == "usage" else 3, "window": 4096}, sample
        ref = send(worker, "sample")
        wait(ref)
        sample = call("read", worker, "--context")
        assert sample["turn"] == ref.split(":")[1]
        assert sample["context"] == {"tokens": 20 if mode == "usage" else 12, "window": 4096}
        assert sample["session_cost"] == (
            {"amount": 2, "currency": "credits"} if mode == "usage" else {"amount": 0.25, "currency": "USD"}
        )
        assert "PRIVATE" not in json.dumps(call("read", worker, "--events"))
        stats = call("read", ref, "--progress")["progress"]
        assert (
            stats["usage"] is None and stats["context"] == sample["context"] and "session_cost" not in stats
        )
        assert call("read", worker, "--capabilities")["context_usage"] == "reported"
        if mode == "v2-usage":
            wait(send(worker, "clear"))
            sample = call("read", worker, "--context")
            assert sample["context"] is None and sample["session_cost"] is None, sample
            assert call("read", worker, "--capabilities")["context_usage"] == "unknown"
        else:
            call("stop", worker, "--close")
            call("send", worker, "--resume")
            assert call("read", worker, "--context")["context"]["tokens"] == 20
    print("atomic first turns, event limits, progress and scoped literal search passed")


def coordination():
    state.mkdir(mode=0o700)
    (state / "limits.json").write_text('{"max_depth":1,"descendants":2}')
    parent = new("", "--name", "lead", "--objective", "split review")
    args = ("--name", "review", "--key", "first", "--parent", "@lead")
    a = new("", *args)
    b = new("", "--parent", parent)
    assert a == new("", *args)
    assert call("read", "@lead")["objective"] == "split review"
    assert {s["id"] for s in call("ls", "--children", sender=parent)["sessions"]} == {a, b}
    assert [s["id"] for s in call("ls", "--siblings", sender=b)["sessions"]] == [a]
    for flags, reason, code in [
        (("--parent", "@lead"), "delegation_limit", 1),
        (("--parent", b), "delegation_limit", 1),
        (("--name", "lead"), "name_conflict", 2),
    ]:
        assert call("new", *flags, "--", sys.executable, agent, code=code)["error"]["code"] == reason
    call("new", "--parent", parent, "--", sys.executable, agent, sender=b, code=1)
    call("read", "@lead", cwd=root, code=3)
    wait(send(parent, "ignore"))
    held = send("@review", "hold")
    blocked = send(b, "permission")
    wait(blocked, 6)
    assert call("ls", "--children", "@lead", "--summary")["summary"] == {
        "total": 2,
        "queued": 0,
        "status": {"running": 1, "permission": 1},
        "latest": {"running": 2},
    }
    assert call("ls", "--summary", "--siblings", sender=b)["summary"]["status"] == {"running": 1}
    assert call("ls", "--summary", "--siblings", "@lead")["summary"]["total"] == 0
    assert call("ls", "--summary", cwd=root)["summary"]["total"] == 0
    call("ls", "--children", "@lead", "--summary", cwd=root, code=3)
    (event,) = call("wait", "--children", "--event", "blocked", "--timeout", "2", sender=parent)["events"]
    assert event["id"] == b and event["event"] == "permission.requested"
    call("stop", blocked)
    wait(blocked, 5)
    call("wait", "@lead", "--children", "--event", "children.settled", "--timeout", "1", code=4)
    live = send(b, "hold")
    with ThreadPoolExecutor(2) as pool:
        pending = pool.submit(call, "wait", live, "--timeout", "4", sender=a, code=5)
        time.sleep(0.15)
        assert call("wait", held, "--timeout", "2", sender=b, code=1)["error"]["code"] == "wait_cycle"
        call("stop", live)
        pending.result()
    call("stop", held)
    wait(held, 5)
    settled = call("wait", "@lead", "--event", "children.settled", "--timeout", "2")
    assert len(settled["events"]) == 1
    children = call("wait", "@lead", "--children", "--after", "0", "--timeout", "2")["events"]
    assert [e for e in children if e["id"] == parent] == settled["events"]
    assert {e["id"] for e in children} == {parent, a, b}
    call("stop", a, "--close")
    call("send", a, "--key", "bad", "--wake", "cancelled", code=1)
    call("send", a, "--resume")
    wait(send(a, "finish"))
    call("stop", a, "--close")
    settled = call(
        "wait", "@lead", "--event", "children.settled", "--after", settled["cursor"], "--timeout", "3"
    )
    call("send", a, "--wake", "review", code=2)
    wake = ("send", "@review", "--key", "once", "--wake", "review")
    ref = call(*wake, sender=b)["ref"]
    assert wait(ref)["status"] == "done" and read(ref)["sender"] == b
    assert call(*wake, sender=b)["ref"] == ref
    assert call("wait", "--project", "--event", "session.resumed", "--timeout", "2")["events"][0]["id"] == a
    args = (
        "wait",
        "@lead",
        "--children",
        "--event",
        "completed",
        "--after",
        settled["cursor"],
        "--timeout",
        "3",
    )
    page = call(*args)
    assert [e["id"] for e in page["events"]] == [a]
    kill()
    assert call(*args) == page and call(*wake, sender=b)["ref"] == ref
    call("send", a, "--key", "new", "--wake", "x", code=1)
    call("wait", "--project", "--event", "completed", "--timeout", "1", cwd=root, code=4)
    print("names, scoped event replay, settlement, delegation limits, wait cycles and wake passed")


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    project, state = root / "project", root / "state"
    project.mkdir()
    env = dict(os.environ, TEST_PAI=pai, PAI_HOME=str(state))
    try:
        state = root / "collection"
        env["PAI_HOME"] = str(state)
        agy_usage()
        collection()
        kill()
        state = root / "reports"
        env["PAI_HOME"] = str(state)
        reports()
        kill()
        state = root / "idle-report"
        env["PAI_HOME"] = str(state)
        idle_report()
        kill()
        state = root / "remote-state"
        remote()
        kill()
        state = root / "coord"
        env["PAI_HOME"] = str(state)
        zsh_install()
        integrations()
        kill()
        state = root / "hooks"
        env["PAI_HOME"] = str(state)
        hooks()
        kill()
        state = root / "wait-graph"
        env["PAI_HOME"] = str(state)
        wait_graph()
        kill()
        state = root / "launch-pressure"
        env["PAI_HOME"] = str(state)
        launch_pressure()
        kill()
        state = root / "automation"
        env["PAI_HOME"] = str(state)
        automation()
        kill()
        state = root / "inspection"
        env["PAI_HOME"] = str(state)
        inspection()
        kill()
        state = root / "coordination"
        env["PAI_HOME"] = str(state)
        coordination()
        kill()
        state = root / "state"
        env["PAI_HOME"] = str(state)
        resources()
        kill()
        state = root / "stream"
        env["PAI_HOME"] = str(state)
        result_streams()
        kill()
        state = root / "regular"
        env["PAI_HOME"] = str(state)
        skills()
        run()
        contracts()
        kill()
        state = root / "upgrade"
        env["PAI_HOME"] = str(state)
        migration()
        kill()
        state = root / "s"
        env["PAI_HOME"] = str(state)
        shell()
        kill()
        state = root / "catalog"
        env["PAI_HOME"] = str(state)
        harnesses()
        kill()
        state = root / "drivers"
        env["PAI_HOME"] = str(state)
        drivers()
    finally:
        kill()
