"""Opt-in 100 live ACP processes, slow mailbox isolation and crash recovery."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

pai = Path(sys.argv[1]).resolve()
agent = Path(__file__).with_name("agent.py").resolve()
count = 100


def call(*args, code=0):
    p = subprocess.run([pai, "--json", *args], cwd=root, env=env,
                       capture_output=True, text=True, timeout=30)
    assert p.returncode == code, (args, p.returncode, p.stdout[:200], p.stderr[:200])
    return json.loads(p.stdout)


def start(i):
    new = ("new", "--parent", parent, "--key", str(i), "--", sys.executable, agent)
    opened = call(*new)
    sid = opened["id"]
    held = call("send", sid, "--key", "active", "hold")["ref"]
    queued = call("send", sid, "--key", "next", str(i))["ref"]
    return i, sid, opened["native"], held, queued, new


def recover(row):
    i, sid, native, held, queued, new = row
    assert call(*new)["id"] == sid
    assert call("send", sid, "--key", "active", "hold")["ref"] == held
    assert call("wait", held, code=5)["status"] == "uncertain"
    assert call("send", sid, "--resume")["native"] == native
    assert call("send", sid, "--key", "next", str(i))["ref"] == queued
    assert call("wait", queued, "--result", "--timeout", "10")["result"] == f"echo {i}"
    events = call("read", sid, "--events")["events"]
    assert [e["kind"] for e in events].count("running") == 2


def shutdown():
    lock = root / "state" / "daemon.lock"
    if not lock.exists():
        return
    pid = int(lock.read_text())
    try:
        os.kill(pid, signal.SIGKILL)
        for _ in range(500):
            time.sleep(.01)
            os.kill(pid, 0)
    except ProcessLookupError:
        return
    raise RuntimeError("test daemon did not exit")


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    env = dict(os.environ, PAI_HOME=str(root / "state"), PAI_SESSION="")
    try:
        parent = call("new", "--name", "lead", "--", sys.executable, agent)["id"]
        with ThreadPoolExecutor(12) as pool:
            t = time.perf_counter()
            rows = list(pool.map(start, range(count)))
            sessions = {s["id"]: s for s in call("ls", "--children", "@lead")["sessions"]}
            assert len(sessions) == count
            assert all(sessions[s]["active_ref"] == h and sessions[s]["queued"] == "1"
                       for _, s, _, h, _, _ in rows)
            mid = time.perf_counter()
            print(f"{count} blocked workers + {count} queued turns in {mid-t:.2f}s", flush=True)
            shutdown()
            assert len(call("ls", "--children", "@lead")["sessions"]) == count
            list(pool.map(recover, rows))
            cursor = "0"
            seen = set()
            for _ in range(2):
                batch = call("wait", "@lead", "--children", "--event", "turn.completed",
                             "--after", cursor, "--timeout", "3")
                assert len(batch["events"]) == 50
                for event in batch["events"]:
                    assert int(event["seq"]) > int(cursor)
                    cursor = event["seq"]
                    seen.add(event["id"] + ":" + event["turn"])
                assert cursor == batch["cursor"]
            assert seen == {r[4] for r in rows}
            print(f"Recovered all in {time.perf_counter()-mid:.2f}s, no duplicate dispatch")
    finally:
        shutdown()
