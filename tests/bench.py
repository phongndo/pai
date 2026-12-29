"""Benchmark a local executable. Options: --collection, --search, --jsonl, --scale, --shell, --memory, --unicode, --varied, --pressure, --pages, --history, --native."""

import json
import os
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from statistics import median
from time import perf_counter_ns

exe = str(Path(sys.argv[1]).resolve())
peer = str(Path(__file__).with_name("agent.py").resolve())
scale = "--scale" in sys.argv[2:]
baseline = str(Path(os.environ["PAI_BASELINE"]).resolve()) if os.environ.get("PAI_BASELINE") else ""


def measure(label, fn, n=100):
    samples = []
    for _ in range(n):
        start = perf_counter_ns()
        fn()
        samples.append((perf_counter_ns() - start) / 1e6)
    print(
        f"{label:30} n={n:3} median={median(samples):7.3f} ms  p95={sorted(samples)[int(n * 0.95) - 1]:7.3f} ms"
    )


def cli(*args):
    return json.loads(subprocess.check_output([exe, "--json", *args], env=env, timeout=10))


def submit(**kwargs):
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(10)
    sock.connect("pai.sock")
    kwargs["cmd"] = "5/" + kwargs["cmd"]
    sock.sendall(json.dumps({"cwd": os.getcwd(), "limit": 1, **kwargs}).encode() + b"\n")
    return sock


def rpc(**kwargs):
    with submit(**kwargs) as sock:
        reply = sock.makefile("rb").readline()
        assert reply[:1] == b"0", reply[:200]
        return json.loads(reply[1:])


def turn(call):
    ref = call("send", agent, "ping")["ref"]
    call("wait", ref)
    assert call("read", ref)["turns"][0]["result"] == "echo ping"


def raw(cmd, ref, message=""):
    sid, _, tid = ref.partition(":")
    return rpc(cmd=cmd, id=sid, turn=tid, args=[ref] if cmd == "wait" else [], message=message)


def rss():
    return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True))


def cpu_seconds():
    # ps reports cumulative CPU time as [hh:]mm:ss[.ss] on a fresh daemon.
    elapsed = subprocess.check_output(["ps", "-o", "time=", "-p", str(pid)], text=True)
    return sum(float(t) * 60**i for i, t in enumerate(reversed(elapsed.split(":"))))


def collection_bench():
    refs = [
        cli(
            "new",
            "--async",
            "--group",
            "bench",
            "--prompt",
            "review " + "x" * 4096,
            "--",
            sys.executable,
            peer,
        )["ref"]
        for _ in range(8)
    ]
    assert cli("wait", *refs, "--all", "--timeout", "10")["remaining"] == 0

    def serial():
        return [cli("read", ref, "--progress") for ref in refs]

    def together():
        return cli("read", *refs, "--progress")["items"]

    assert [s["ref"] for s in serial()] == [s["ref"] for s in together()] == refs
    measure("8 CLI progress reads", serial, 25)
    measure("1 CLI batch progress read", together, 25)
    measure("1 CLI batch wait --brief", lambda: cli("wait", *refs, "--all", "--brief"), 25)

    def size(*args):
        return len(subprocess.check_output([exe, "--json", *args], env=env, timeout=10))

    print(
        "Result wire bytes, 8 x 4 KiB",
        sum(size("wait", ref, "--result") for ref in refs),
        "batch brief",
        size("wait", *refs, "--all", "--brief"),
    )
    burst_ref = cli("send", agent, "burst")["ref"]
    cli("wait", burst_ref, "--timeout", "10")
    measure("Progress after 4k events", lambda: rpc(cmd="read", id=agent, mode="--progress"))
    for ref in refs:
        cli("stop", ref.split(":")[0], "--close")
    cli("stop", agent, "--close")


def search_bench():
    # Populate only this benchmark's temporary DB. Exercise the real
    # insert triggers without launching thousands of harness processes.
    cli("stop", agent, "--close")
    with sqlite3.connect("pai.db") as db:
        db.execute(
            """with recursive n(i) as (values(1) union all select i+1 from n where i<5000)
                      insert into sessions(id,cwd,status)
                      select printf('%016x',i),?,'offline' from n""",
            (os.getcwd(),),
        )
        db.execute(
            """with recursive n(i) as (values(1) union all select i+1 from n where i<30)
                      insert into turns(id,prompt)
                      select s.id,'example from history' from sessions s cross join n where s.id!=?""",
            (agent,),
        )
        (pages,) = db.execute("pragma page_count").fetchone()
        (size,) = db.execute("pragma page_size").fetchone()
    db.close()
    print(f"5,000 synthetic mailboxes, 150,000 turns, database {pages * size / 1048576:.1f} MiB")
    with subprocess.Popen([exe, "--jsonl"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
        stdin, stdout = p.stdin, p.stdout
        assert stdin is not None and stdout is not None

        def page():
            stdin.write(b'{"cmd":"read","project":true,"grep":"no-such-text"}\n')
            stdin.flush()
            reply = json.loads(stdout.readline())["response"]
            assert reply["scanned"] == 64 and reply["truncated"] and not reply["matches"]

        page()
        measure("JSONL project search, 64 turns", page, 20)
        stdin.close()
        assert p.wait(timeout=5) == 0


def stream_bench():
    workers = [agent] + [cli("new", "--", sys.executable, peer)["id"] for _ in range(7)]
    with subprocess.Popen([exe, "--jsonl"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
        stdin, stdout = p.stdin, p.stdout
        assert stdin is not None and stdout is not None

        def exchange(request):
            stdin.write(json.dumps(request).encode() + b"\n")
            stdin.flush()
            out = json.loads(stdout.readline())
            assert out["exit_code"] == 0
            return out["response"]

        def stream(cmd, target, message=""):
            if cmd == "send":
                return exchange({"cmd": cmd, "id": target, "message": message})
            return exchange({"cmd": cmd, "refs": [target], "result": True})

        def batch(run):
            refs = [run("send", worker, "ping")["ref"] for worker in workers]
            for ref in refs:
                assert run("wait", ref)["result"] == "echo ping"

        def separate(cmd, target, message=""):
            return cli(cmd, target, message if cmd == "send" else "--result")

        exchange({"cmd": "ls"})
        measure("CLI ls, 8 workers", lambda: cli("ls"))
        measure("JSONL ls, 8 workers", lambda: exchange({"cmd": "ls"}))
        measure("CLI 8 send + wait --result", lambda: batch(separate), 25)
        measure("JSONL 8 send + wait --result", lambda: batch(stream), 25)
        stdin.close()
        assert p.wait(timeout=5) == 0
    for worker in workers:
        cli("stop", worker, "--close")


def shell_startup(ref):
    # Same shell, daemon, arguments and redirection for every call. The
    # integration is loaded once. No timed command runs in a subshell.
    script = r"""
set -eu
zmodload zsh/datetime
eval "$("$1" --shell zsh)"
[[ $(whence -w pai) == "pai: function" ]]
measure() {
    local -a samples
    local -F 6 start
    local i
    "$@" >/dev/null
    for i in {1..101}; do
        start=$EPOCHREALTIME
        "$@" >/dev/null
        samples+=( $(( (EPOCHREALTIME-start)*1000000 )) )
    done
    samples=("${(@on)samples}")
    printf '%-9s %-12s  n=101 median=%7.0f us  p95=%7.0f us\n' "$kind" "$3" "$samples[51]" "$samples[96]"
}
# A missing socket or unsupported integration must fail this benchmark
# instead of silently running an executable from PATH.
PATH=/nonexistent
for kind in baseline fresh direct; do
    case $kind in
        baseline) [[ -n $3 ]] || continue; runner=$3 ;;
        fresh) runner=$1 ;;
        direct) runner=pai ;;
    esac
    measure "$runner" --json --version
    measure "$runner" --json ls
    measure "$runner" --json read "$2"
    measure "$runner" --json wait "$2"
done
"""
    subprocess.run(["zsh", "-fc", script, "bench", exe, ref, baseline], env=env, check=True, timeout=60)


def burst(driver=None):
    if driver:
        # Only the isolated fixture directory is on PATH during launch.
        wrapper = Path.cwd() / driver
        wrapper.write_text(f"#!{sys.executable}\n" + Path(peer).with_name("native.py").read_text())
        wrapper.chmod(0o700)
        original = env["PATH"]
        try:
            env["PATH"] = os.getcwd()
            worker = cli("new", driver, "--driver", "native")["id"]
        finally:
            env["PATH"] = original
    else:
        worker = cli("new", "--", sys.executable, peer)["id"]
    ref = raw("send", agent, "quick")["ref"]
    raw("wait", ref)
    measure("Peer read, idle", lambda: raw("read", ref))
    samples, durations = [], []
    for _ in range(5):
        start = perf_counter_ns()
        active = raw("send", worker, "burst")["ref"]
        with submit(cmd="wait", args=[active]) as wait:
            import select

            while not select.select([wait], [], [], 0)[0]:
                t = perf_counter_ns()
                assert raw("read", ref)["turns"][0]["status"] == "done"
                samples.append((perf_counter_ns() - t) / 1e6)
            assert wait.makefile("rb").readline().startswith(b"0")
        durations.append((perf_counter_ns() - start) / 1e6)
        assert raw("read", active)["turns"][0]["result"] == ("echo burst" if driver else "burst done")
        if driver:
            db = sqlite3.connect("file:pai.db?mode=ro", uri=True)
            try:
                rows = db.execute(
                    "select kind,data from events where turn=? and kind like 'tool%' order by seq",
                    (active.split(":")[1],),
                )
                assert [(k, json.loads(d)["toolCallId"]) for k, d in rows] == [
                    (k, f"t{i}") for i in range(2000) for k in ("tool_call", "tool_call_update")
                ]
            finally:
                db.close()
    print(f"{driver or 'ACP'} {4000 if driver else 4001} tool events median={median(durations):.3f} ms")
    print(
        f"Peer read under load n={len(samples)} median={median(samples):.3f} ms "
        f"p95={sorted(samples)[int(len(samples) * 0.95)]:.3f} ms"
    )
    cli("stop", worker, "--close")


def memory(mode):
    from concurrent.futures import ThreadPoolExecutor
    from time import sleep

    workers = [agent] + [cli("new", "--", sys.executable, peer)["id"] for _ in range(7)]
    if mode == "--unicode":
        prompt = "unicode-result"
        expected = "".join("a" + ('派🚀e\u0301\n\t"\\\x01' + str(i)) * 8192 for i in range(6))
    elif mode == "--varied":
        prompt = "varied-result"
        expected = "".join(chr(0x4E00 + i) for i in range(4096)) * 64
    else:
        prompt = "large"
        expected = "x" * (6 * 131072)
    refs = [raw("send", w, prompt)["ref"] for w in workers]
    for ref in refs:
        raw("wait", ref)

    def fetch(ref):
        assert raw("read", ref)["turns"][0]["result"] == expected

    cpu = cpu_seconds()
    start = perf_counter_ns()
    rounds, repeats = (4, 25) if mode == "--memory" else (2, 5)
    with ThreadPoolExecutor(8) as pool:
        for _ in range(rounds):
            list(pool.map(fetch, refs * repeats))
            print(f"RSS after {len(refs) * repeats} more 768 KiB replies", rss(), "KiB")
    print(
        f"{rounds * len(refs) * repeats} verified reads in {(perf_counter_ns() - start) / 1e9:.2f}s, daemon CPU {cpu_seconds() - cpu:.2f}s"
    )
    for worker in workers:
        cli("stop", worker, "--close")
    sleep(1)
    print("Released daemon RSS", rss(), "KiB")


def large_answers(count):
    refs = []
    for i in range(count):
        ref = raw("send", agent, f"large:{i}")["ref"]
        assert raw("wait", ref)["status"] == "done"
        refs.append(ref)
    cli("stop", agent, "--close")
    return refs


def pressure():
    # Distinct durable answers prevent reply sharing or a single hot row
    # from hiding the cost of slow consumers. Keep every socket open.
    from time import sleep

    refs = large_answers(128)
    sleep(1)
    print(f"Before readers {rss()} KiB")
    clients = []
    start = perf_counter_ns()
    for i, ref in enumerate(refs):
        if i % 2:
            sock = submit(cmd="wait", args=[ref], mode="--result")
        else:
            sock = submit(cmd="read", id=agent, turn=ref.split(":")[1])
        assert sock.recv(1) == b"0"
        clients.append(sock)
        if len(clients) in (1, 16, 64, 128):
            print(f"RSS with {len(clients):3} slow readers {rss()} KiB")
    measure("Socket ls with slow readers", lambda: rpc(cmd="ls"), 30)
    for i, sock in enumerate(clients):
        with sock, sock.makefile("rb") as f:
            row = json.loads(f.readline())
            if i % 2 == 0:
                (row,) = row["turns"]
            assert row["ref"] == refs[i]
            assert row["result"] == "".join(f"large:{i}/{n}".ljust(131072, "x") for n in range(6))
    print(f"128 verified 768 KiB replies in {(perf_counter_ns() - start) / 1e9:.3f}s")
    sleep(1)
    print(f"After readers {rss()} KiB")


def pages():
    from shutil import which

    refs = large_answers(20)
    clients = [socket.socket(socket.AF_UNIX) for _ in range(16)]
    for sock in clients:
        sock.settimeout(10)
        sock.connect("pai.sock")
    rpc(cmd="ls")  # All clients accepted by this isolated benchmark daemon.
    request = {"cmd": "5/read", "id": agent, "cwd": os.getcwd(), "limit": 20}
    wire = json.dumps(request).encode() + b"\n"
    # Make every client readable in one poll batch to expose scratch peaks.
    os.kill(pid, signal.SIGSTOP)
    try:
        for sock in clients:
            sock.sendall(wire)
    finally:
        os.kill(pid, signal.SIGCONT)
    for sock in clients:
        assert sock.recv(1) == b"0"
    print(f"RSS with 16 history pages {rss()} KiB")
    if sys.platform == "darwin" and which("vmmap"):
        report = subprocess.run(
            ["vmmap", "-summary", str(pid)], capture_output=True, check=False, text=True, timeout=5
        )
        for line in report.stdout.splitlines():
            if line.startswith("Physical footprint"):
                print(line)
    for sock in clients:
        with sock, sock.makefile("rb") as f:
            rows = json.loads(f.readline())["turns"]
            assert [r["ref"] for r in rows] == refs[::-1]
            for i, row in enumerate(reversed(rows)):
                assert row["result_truncated"] and row["result"] == f"large:{i}/0".ljust(65536, "x") + "…"


def history():
    # Exercise normal ACP ingestion and durable reads, including an old
    # turn, a missing context report and a coordinator resuming its cursor.
    worker = cli("new", "--parent", agent, "--", sys.executable, peer)["id"]
    refs = []
    for prompt in ["ping"] + ["burst"] * 16:
        ref = raw("send", worker, prompt)["ref"]
        assert raw("wait", ref)["status"] == "done"
        refs.append(ref)
    turns = [ref.split(":")[1] for ref in refs]
    with sqlite3.connect("file:pai.db?mode=ro", uri=True) as db:
        (count,) = db.execute(
            "select count(*) from events where kind in ('tool_call','tool_call_update')"
        ).fetchone()
        (pages,) = db.execute("pragma page_count").fetchone()
        (size,) = db.execute("pragma page_size").fetchone()
    db.close()
    assert count == 16 * 4001
    print(f"{len(refs)} turns, {count:,} tool events, database {pages * size // 1024} KiB, RSS {rss()} KiB")

    def replay(scope, args):
        page = rpc(
            cmd="wait", mode="--after", args=args, after="0", scope=scope, filter="completed", timeout=2
        )
        assert [e["turn"] for e in page["events"]] == turns
        assert page["cursor"] == page["events"][-1]["seq"]

    def old():
        rows = rpc(cmd="read", id=worker, turn=turns[0], mode="--events")["events"]
        assert [e["kind"] for e in rows] == ["done", "running", "queued"]

    def context():
        assert rpc(cmd="read", id=worker, mode="--context")["context"] is None

    def children():
        page = cli("wait", agent, "--children", "--event", "completed", "--after", "0", "--timeout", "2")
        assert [e["turn"] for e in page["events"]] == turns

    def catch_up():
        children()
        assert cli("read", refs[0], "--events")["events"][0]["turn"] == turns[0]
        assert cli("read", worker, "--context")["context"] is None

    measure("Socket latest events", lambda: rpc(cmd="read", id=worker, mode="--events"), 30)
    start = cpu_seconds()
    measure("Socket old turn events", old, 30)
    measure("Socket context", context, 30)
    measure("Socket session completions", lambda: replay("", [worker]), 30)
    measure("Socket child completions", lambda: replay("--children", [agent]), 30)
    measure("Socket project completions", lambda: replay("--project", []), 30)
    print(f"Daemon CPU for 150 history requests {cpu_seconds() - start:.2f}s")
    measure("CLI child completions", children, 30)
    measure("CLI catch-up (three commands)", catch_up, 30)
    cli("stop", worker, "--close")
    cli("stop", agent, "--close")


def stalled():
    other = cli("new", "--", sys.executable, peer)["id"]
    hold = raw("send", other, "hold")["ref"]
    waits = []
    for count in [32, 128, 512] if scale else [32]:
        while len(waits) < count:
            waits.append(submit(cmd="wait", args=[hold]))
            if len(waits) % 32 == 0:
                # Barrier behind the preceding connections in the accept queue.
                assert raw("read", hold)["turns"][0]["status"] == "running"
        measure(f"Socket turn, {count} other waits", lambda: turn(raw))
    raw("stop", hold)
    for sock in waits:
        with sock:
            reply = sock.makefile("rb").readline()
            assert reply[:1] == b"5" and json.loads(reply[1:])["status"] == "cancelled"
    cli("stop", other, "--close")


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    env = dict(os.environ, PAI_HOME=os.getcwd(), PAI_SESSION="")
    measure("CLI --version", lambda: cli("--version"))
    start = perf_counter_ns()
    cli("ls")
    pid = int(Path("daemon.lock").read_text())
    try:
        print(f"Cold ls {(perf_counter_ns() - start) / 1e6:.3f} ms, binary {Path(exe).stat().st_size} bytes")
        measure("CLI ls", lambda: cli("ls"))
        measure("Socket ls", lambda: rpc(cmd="ls"))
        print("Idle daemon RSS", rss(), "KiB")
        agent = cli("new", "--", sys.executable, peer)["id"]
        if "--collection" in sys.argv[2:]:
            collection_bench()
            sys.exit(0)
        if "--search" in sys.argv[2:]:
            search_bench()
            sys.exit(0)
        if "--jsonl" in sys.argv[2:]:
            stream_bench()
            sys.exit(0)
        if "--pages" in sys.argv[2:]:
            pages()
            sys.exit(0)
        if "--pressure" in sys.argv[2:]:
            pressure()
            sys.exit(0)
        if "--native" in sys.argv[2:]:
            for driver in ("codex", "claude", "pi"):
                burst(driver)
            cli("stop", agent, "--close")
            sys.exit(0)
        if "--history" in sys.argv[2:]:
            history()
            sys.exit(0)
        for mode in ("--memory", "--unicode", "--varied"):
            if mode in sys.argv[2:]:
                memory(mode)
                sys.exit(0)
        if "--shell" in sys.argv[2:]:
            ref = cli("send", agent, "ping")["ref"]
            cli("wait", ref)
            shell_startup(ref)
            cli("stop", agent, "--close")
            sys.exit(0)
        measure("Socket send + wait + read", lambda: turn(raw))
        measure("CLI send + wait + read", lambda: turn(cli), 40)
        stalled()
        burst()
        measure("Read oldest turn by ID", lambda: raw("read", agent + ":1"))
        print("Warm daemon RSS", rss(), "KiB")
        if scale:
            workers = [cli("new", "--", sys.executable, peer)["id"] for _ in range(16)]
            held = [raw("send", worker, "hold")["ref"] for worker in workers]
            measure("Turn, 16 stalled workers", lambda: turn(raw))
            for worker, ref in zip(workers, held):
                raw("stop", ref)
                with submit(cmd="wait", args=[ref]) as sock:
                    assert sock.makefile("rb").readline().startswith(b"5")
                cli("stop", worker, "--close")
            measure("Turn, same 16 offline", lambda: turn(raw))
        cli("stop", agent, "--close")
    finally:
        os.kill(pid, signal.SIGTERM)
        os.chdir("/")
