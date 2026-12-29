"""Opt-in lifecycle smoke test. Use fresh homes and no model prompts."""

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

pai = Path(sys.argv[1]).resolve()
cases = {
    "pi": (["--mode", "rpc"], [{"id": "1", "type": "get_state"}]),
    "claude": (
        ["-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json"],
        [{"type": "control_request", "request_id": "1", "request": {"subtype": "initialize"}}],
    ),
    "codex": (
        ["app-server"],
        [
            {
                "id": 1,
                "method": "initialize",
                "params": {"clientInfo": {"name": "test", "title": "test", "version": "1"}},
            },
            {"method": "initialized", "params": {}},
            {"id": 2, "method": "hooks/list", "params": {"cwds": []}},
        ],
    ),
}


def check(name):
    exe = shutil.which(name)
    if not exe:
        return "missing"
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        project = root / "project"
        project.mkdir()
        state = root / "state"
        env = {
            "PATH": f"{pai.parent}:{os.environ['PATH']}",
            "HOME": str(root),
            "PAI_HOME": str(state),
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_AUTOUPDATER": "1",
        }

        def call(*args):
            return json.loads(
                subprocess.check_output([pai, "--json", *args], cwd=project, env=env, timeout=8)
            )

        argv, messages = cases[name]
        proc = None
        try:
            assert call("install", name)["targets"][0]["bridge_status"] == "installed"
            proc = subprocess.Popen(
                [exe, *argv],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE if name == "codex" else subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                cwd=project,
                env=env,
                start_new_session=True,
            )
            assert proc.stdin is not None
            for msg in messages:
                proc.stdin.write(json.dumps(msg).encode() + b"\n")
                proc.stdin.flush()
                time.sleep(0.25)
            if name == "codex":
                stdout, _ = proc.communicate(timeout=12)
                result = next(
                    json.loads(line) for line in stdout.splitlines() if json.loads(line).get("id") == 2
                )
                hooks = [hook for entry in result["result"]["data"] for hook in entry["hooks"]]
                assert len(hooks) == 4
                return {"recognized": len(hooks), "trust": sorted({h["trustStatus"] for h in hooks})}
            status = subprocess.run(
                [pai, "--json", "wait", "--project", "--event", "native.started", "--timeout", "6"],
                cwd=project,
                env=env,
                capture_output=True,
                check=False,
                timeout=10,
            )
            if status.returncode != 0:
                return "no_start_observed"
            events = json.loads(status.stdout)["events"]
            assert len(events) == 1 and events[0]["detail"] == name
            assert not call("ls")["sessions"]
            return "start_observed"
        finally:
            if proc:
                if proc.stdin is not None:
                    proc.stdin.close()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
            call("uninstall", name)
            lock = state / "daemon.lock"
            if lock.exists():
                os.kill(int(lock.read_text()), signal.SIGTERM)


for target in sys.argv[2:] or cases:
    print(target, check(target), flush=True)
