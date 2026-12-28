"""Small local benchmark against the packaged CLI and the deterministic ACP peer."""
import json
import os
from pathlib import Path
import signal
import socket
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns

exe = str(Path(sys.argv[1]).resolve())
peer = str(Path(__file__).with_name("agent.py").resolve())


def measure(label, fn, n=100):
    samples = []
    for _ in range(n):
        start = perf_counter_ns()
        fn()
        samples.append((perf_counter_ns() - start) / 1e6)
    print(f"{label:30} n={n:3} median={median(samples):7.3f} ms  p95={sorted(samples)[int(n*.95)-1]:7.3f} ms")


def cli(*args):
    return json.loads(subprocess.check_output([exe, "--json", *args], env=env, timeout=10))


def rpc(**kwargs):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(5)
        sock.connect("pai.sock")
        sock.sendall(json.dumps({"cwd": os.getcwd(), "limit": 1, **kwargs}).encode() + b"\n")
        reply = sock.makefile("rb").readline()
        assert reply[:1] == b"0", reply[:200]
        return json.loads(reply[1:])


def turn(call):
    ref = call("send", agent, "ping")["ref"]
    call("wait", ref)
    assert call("read", ref)["turns"][0]["result"] == "echo ping"


def raw(cmd, ref, message=""):
    sid, _, tid = ref.partition(":")
    return rpc(cmd=cmd, id=sid, turn=tid, args=[ref], message=message)


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    env = dict(os.environ, PAI_HOME=os.getcwd(), PAI_SESSION="")
    measure("CLI --version", lambda: cli("--version"))
    start = perf_counter_ns()
    cli("ls")
    pid = int(Path("daemon.lock").read_text())
    try:
        print(f"Cold ls {(perf_counter_ns()-start)/1e6:.3f} ms, binary {Path(exe).stat().st_size} bytes")
        measure("CLI ls", lambda: cli("ls"))
        measure("Socket ls", lambda: rpc(cmd="ls"))
        print("Idle daemon RSS", subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip(), "KiB")
        agent = cli("new", "--", sys.executable, peer)["id"]
        measure("Socket send + wait + read", lambda: turn(raw))
        measure("CLI send + wait + read", lambda: turn(cli), 40)
        cli("stop", agent, "--close")
    finally:
        os.kill(pid, signal.SIGTERM)
        os.chdir("/")
