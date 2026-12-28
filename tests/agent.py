"""Strict, deterministic ACP v1 peer. No provider or network access."""
import json
import os
import sys
import signal
from pathlib import Path
import time

mode = sys.argv[1] if len(sys.argv) > 1 else ""
session = "native-" + os.environ["PAI_SESSION"]
active = None
pending = False
if mode == "independent":
    os.set_blocking(0, False)
    assert os.get_blocking(1)
    os.set_blocking(0, True)
if mode == "stuck":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)


model, effort = "small", "low"


def options():
    levels = ["low", "high"] if model == "large" else ["low"]
    return [
        dict(id="access", category="mode", type="select", currentValue="ask",
             options=[{"value": "bypass"}]),
        dict(id="engine", category="model", type="select", currentValue=model,
             options=[{"group": "vendor", "options": [{"value": "small"}, {"value": "large"}]}]),
        dict(id="reason", category="thought_level", type="select", currentValue=effort,
             options=[dict(value=level) for level in levels])
    ]


def emit(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}, ensure_ascii=False), flush=True)


def update(kind, **fields):
    emit(method="session/update", params={
        "sessionId": session, "update": {"sessionUpdate": kind, **fields}
    })


def chunk(text):
    update("agent_message_chunk", content={"type": "text", "text": text})


def finish(text="", reason="end_turn"):
    global active
    if text:
        chunk(text)
    emit(id=active, result={"stopReason": reason})
    active = None


for line in sys.stdin:
    m = json.loads(line)
    assert m["jsonrpc"] == "2.0"
    op, params, rid = m.get("method"), m.get("params", {}), m.get("id")
    if op == "initialize":
        assert params["clientCapabilities"] == {} and params["protocolVersion"] == 1
        emit(id=rid, result={"protocolVersion": 2 if mode == "wrong" else 1,
                             "agentCapabilities": {"loadSession": mode != "fresh"}})
    elif op in ("session/new", "session/load"):
        assert params["cwd"] == os.getcwd() and params["mcpServers"] == []
        if mode == "unopened":
            Path("unopened").write_text(os.environ["PAI_SESSION"])
            assert not sys.stdin.readline()  # Daemon interrupted during setup.
            break
        config = {"configOptions": options()} if mode in ("options", "ignored") else {}
        if op == "session/load":
            assert mode != "fresh" and params["sessionId"] == session
            chunk("old replay")
            if mode == "lost":
                emit(id=rid, error={"code": -32000, "message": "missing session"})
                continue
            emit(id=rid, result={"sessionId": "other"} if mode == "swapped" else config)
        else:
            emit(id=rid, result={"sessionId": session, **config})
        if op == "session/load" and mode == "silent":
            continue
        if op == "session/load":
            time.sleep(.035)
        update("available_commands_update", availableCommands=[{"name": "echo", "description": "Echo"}])
    elif op == "session/set_config_option":
        assert params["sessionId"] == session and mode in ("options", "ignored")
        if params["configId"] == "engine":
            assert params["value"] == "large"
            if mode != "ignored":
                model = "large"
        else:
            assert params["configId"] == "reason" and params["value"] == "high" and model == "large"
            effort = "high"
        emit(id=rid, result={"configOptions": options()})
    elif op == "session/prompt":
        assert active is None and params["sessionId"] == session
        active = rid
        text = params["prompt"][0]["text"]
        update("agent_thought_chunk", content={"type": "text", "text": "PRIVATE"})
        if text in ("hold", "revoke", "ignore-cancel"):
            continue
        if text == "crash":
            sys.exit(10)
        if text == "broken":
            print("bad frame", flush=True)
            continue
        if text == "config-change":
            effort = "low"
            update("config_option_update", configOptions=options())
            finish("changed")
        elif mode == "options":
            finish(model + "/" + effort)
        elif text == "wrong-id":
            emit(id=rid + 1, result={"stopReason": "end_turn"})
        elif text in ("large", "oversized"):
            for _ in range(9 if text == "oversized" else 6):
                chunk("x" * 131072)
            finish()
        elif text == "fail":
            emit(id=rid, error={"code": -32001, "message": "mock failure"})
            active = None
        elif text in ("permission", "duplicate", "multiple"):
            pending = True
            params = {
                "sessionId": session,
                "toolCall": {"toolCallId": "1", "title": "Check file"},
                "options": [{"optionId": kind, "kind": kind, "name": kind}
                            for kind in ("allow_once", "reject_once", "allow_always")]
            }
            emit(id="approval", method="session/request_permission", params=params)
            if text == "multiple":
                emit(id="second", method="session/request_permission", params=params)
            if text == "duplicate":
                emit(id="approval", method="session/request_permission", params=params)
        elif text == "burst":
            update("tool_call", toolCallId="tool1", status="in_progress", title="start")
            for i in range(4000):
                update("tool_call_update", toolCallId="tool1", status="in_progress", title=str(i))
            finish("burst done")
        elif text == "delegate":
            import subprocess
            pai = os.environ["TEST_PAI"]
            child = subprocess.check_output([pai, "new", "--", sys.executable, __file__], text=True).strip()
            ref = subprocess.check_output([pai, "send", child, "hello"], text=True).strip()
            subprocess.check_call([pai, "wait", ref], stdout=subprocess.DEVNULL)
            finish(ref)
        elif text == "probe":
            emit(id=100, method="fs/read_text_file", params={"sessionId": session, "path": "/missing"})
        elif text == "limited":
            finish("partial", "max_tokens")
        else:
            chunk("echo ")
            finish(text)
    elif op == "session/cancel":
        assert rid is None and params["sessionId"] == session and not pending
        if text == "ignore-cancel":
            continue
        if text == "revoke":
            update("available_commands_update", availableCommands=[])
        finish(reason="cancelled")
    elif rid == 100:
        assert m["error"]["code"] == -32601
        finish("client refused")
    elif rid == "approval" and text == "multiple":
        assert m["result"]["outcome"]["optionId"] == "reject_once"
    elif rid in ("approval", "second"):
        assert pending
        pending = False
        outcome = m["result"]["outcome"]
        if outcome["outcome"] == "selected":
            finish(outcome["optionId"])
    else:
        raise AssertionError(m)

if mode in ("save", "stuck"):
    Path(session + ".closing").touch()
    if mode == "stuck":
        time.sleep(30)
    time.sleep(.035)
    Path(session + ".saved").touch()
