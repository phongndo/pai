"""Opt-in async batch, full queues, cancellation and crash recovery with 1-100 ACP workers."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

pai = Path(sys.argv[1]).resolve()
agent = Path(__file__).with_name("agent.py").resolve()
count = int(sys.argv[2]) if len(sys.argv) > 2 else 100
if not 1 <= count <= 100:
    raise SystemExit("choose 1 to 100 workers")


def call(*args, code=0):
    p = subprocess.run(
        [pai, "--json", *args], cwd=root, env=env, capture_output=True, check=False, text=True, timeout=30
    )
    assert p.returncode == code, (args, p.returncode, p.stdout[:200], p.stderr[:200])
    return json.loads(p.stdout)


def dispatch():
    jobs = [
        {
            "cmd": "new",
            "parent": parent,
            "key": str(i),
            "tag": str(i),
            "prompt": "hold",
            "async": True,
            "argv": [sys.executable, str(agent)],
        }
        for i in range(count)
    ]
    wire = "".join(json.dumps(row) + "\n" for row in jobs)
    lines = subprocess.check_output([pai, "--jsonl"], cwd=root, env=env, input=wire, text=True, timeout=60)
    replies = [json.loads(line) for line in lines.splitlines()]
    assert len(replies) == count
    for job, row in zip(jobs, replies):
        assert row["tag"] == job["tag"] and row["exit_code"] == 0, row
        assert row["response"]["status"] == "accepted"
    return [r["response"] for r in replies]


def check_group(status, latest, queued):
    assert call(*scope, "--summary")["summary"] == {
        "total": count,
        "queued": queued,
        "status": {status: count},
        "latest": {latest: count},
    }


def start(i, receipt):
    # Synchronous replay waits for the original setup, with no new launch.
    new = ("new", "--parent", parent, "--key", str(i), "--prompt", "hold", "--", sys.executable, agent)
    opened = call(*new)
    sid, held = receipt["id"], receipt["ref"]
    assert opened["id"] == sid and opened["ref"] == held
    removed = call("send", sid, "--key", "remove", "never")["ref"]
    assert call("stop", removed)["status"] == "cancelled"
    queued = call("send", sid, "--key", "next", str(i))["ref"]
    return i, sid, opened["native"], held, queued, removed, new


def recover(row):
    i, sid, native, held, queued, removed, new = row
    assert call(*new)["ref"] == held
    assert call("send", sid, "--key", "remove", "never")["ref"] == removed
    assert call("wait", removed, code=5)["status"] == "cancelled"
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
            time.sleep(0.01)
            os.kill(pid, 0)
    except ProcessLookupError:
        return
    raise RuntimeError("test daemon did not exit")


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    env = dict(os.environ, PAI_HOME=str(root / "state"), PAI_SESSION="")
    state = root / "state"
    state.mkdir(mode=0o700)
    (state / "limits.json").write_text(json.dumps({"workers": count + 1, "queue": 1, "total_queue": count}))
    scope = ("ls", "--children", "@lead")
    try:
        parent = call("new", "--name", "lead", "--", sys.executable, agent)["id"]
        with ThreadPoolExecutor(12) as pool:
            t = time.perf_counter()
            receipts = dispatch()
            admitted = time.perf_counter()
            rows = list(pool.map(start, range(count), receipts))
            assert call("new", "--", sys.executable, agent, code=1)["error"]["code"] == "worker_limit"
            # A full queue still permits immediate work in an independent idle session.
            head = call("send", parent, "hold")["ref"]
            assert call("send", parent, "overflow", code=1)["error"]["code"] == "queue_full"
            call("stop", head)
            assert call("wait", head, "--timeout", "5", code=5)["status"] == "cancelled"
            check_group("running", "queued", count)
            snapshot = call(*scope, "--checkpoint")
            assert len(snapshot["checkpoint"]) == min(20, count) and snapshot["truncated"] == (count > 20)
            for start_at in range(0, count, 64):
                active = [row[3] for row in rows[start_at : start_at + 64]]
                stats = call("read", *active, "--progress")
                items = stats["items"] if len(active) > 1 else [stats]
                assert [row["ref"] for row in items] == active
                assert all(row["progress"]["status"] == "running" for row in items)
            sessions = {s["id"]: s for s in call(*scope)["sessions"]}
            assert len(sessions) == count
            assert all(
                sessions[s]["active_ref"] == h and sessions[s]["queued"] == "1" for _, s, _, h, *_ in rows
            )
            mid = time.perf_counter()
            print(
                f"{count} accepted in {admitted - t:.3f}s, blocked + cancelled + queued in {mid - t:.2f}s",
                flush=True,
            )
            shutdown()
            check_group("offline", "queued", count)
            list(pool.map(recover, rows))
            check_group("idle", "done", 0)
            for start_at in range(0, count, 64):
                completed = [row[4] for row in rows[start_at : start_at + 64]]
                items = call("wait", *completed, "--all", "--brief", "--timeout", "5")["items"]
                assert [row["ref"] for row in items] == completed
                assert all(row["brief"] == f"echo {i}" for i, row in enumerate(items, start_at))
            cursor = "0"
            seen = set()
            while len(seen) < count:
                batch = call(
                    "wait",
                    "@lead",
                    "--children",
                    "--event",
                    "turn.completed",
                    "--after",
                    cursor,
                    "--timeout",
                    "3",
                )
                assert len(batch["events"]) == min(50, count - len(seen))
                for event in batch["events"]:
                    assert int(event["seq"]) > int(cursor)
                    cursor = event["seq"]
                    ref = event["id"] + ":" + event["turn"]
                    assert ref not in seen
                    seen.add(ref)
                assert cursor == batch["cursor"]
            assert seen == {r[4] for r in rows}
            settled = call(
                "wait", "@lead", "--event", "children.settled", "--after", cursor, "--timeout", "3"
            )
            assert settled["events"][0]["id"] == parent
            print(f"Recovered all in {time.perf_counter() - mid:.2f}s, no duplicate dispatch")
    finally:
        shutdown()
