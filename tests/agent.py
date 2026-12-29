"""Strict, deterministic ACP v1 and v2 peer. No provider or network access."""

import json
import os
import signal
import sys
import time
from pathlib import Path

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
        {
            "id": "access",
            "category": "mode",
            "type": "select",
            "currentValue": "ask",
            "options": [{"value": "bypass"}],
        },
        {
            "id": "engine",
            "category": "model",
            "type": "select",
            "currentValue": model,
            "options": [{"group": "vendor", "options": [{"value": "small"}, {"value": "large"}]}],
        },
        {
            "id": "reason",
            "category": "thought_level",
            "type": "select",
            "currentValue": effort,
            "options": [{"value": level} for level in levels],
        },
    ]


def emit(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}, ensure_ascii=False), flush=True)


def update(kind, **fields):
    emit(method="session/update", params={"sessionId": session, "update": {"sessionUpdate": kind, **fields}})


def chunk(text):
    update("agent_message_chunk", content={"type": "text", "text": text})


def finish(text="", reason="end_turn"):
    global active
    if text:
        chunk(text)
    emit(id=active, result={"stopReason": reason})
    active = None


def v2():
    global model, effort

    def config():
        result = options()
        for o in result:
            o["configId"] = o.pop("id")
        return {"configOptions": result}

    def state(value, **extra):
        update("state_update", state=value, **extra)

    def part(text):
        return {"type": "text", "text": text}

    busy = False
    for line in sys.stdin:
        m = json.loads(line)
        op, p, rid = m.get("method"), m.get("params", {}), m.get("id")
        assert m["jsonrpc"] == "2.0"
        if op == "initialize":
            assert p["protocolVersion"] == 2 and p["capabilities"] == {} and p["info"]["name"] == "pai"
            emit(
                id=rid,
                result={
                    "protocolVersion": 2,
                    "info": {"name": "test", "version": "1"},
                    "capabilities": {} if mode == "v2-none" else {"session": {}},
                },
            )
        elif op in ("session/new", "session/resume"):
            assert p["cwd"] == os.getcwd() and "replayFrom" not in p
            if op == "session/resume":
                assert p["sessionId"] == session
                if mode != "v2-no-sync":
                    state("running" if mode == "v2-busy" else "idle")
            update("available_commands_update", availableCommands=[{"name": "stale", "type": "command"}])
            update("config_option_update", **config())
            if mode == "v2-usage":
                update(
                    "usage_update",
                    used=3,
                    size=4096,
                    cost={"amount": 0.25, "currency": "USD", "_meta": {"secret": "PRIVATE"}},
                )
            snapshot = (
                {}
                if mode == "v2-empty"
                else {
                    **config(),
                    "availableCommands": [
                        {"name": "echo", "type": "command"},
                        {"name": "future", "type": "other"},
                    ],
                }
            )
            emit(id=rid, result={"sessionId": session, **snapshot})
        elif op == "session/set_config_option":
            assert p["type"] == "select" and p["sessionId"] == session
            if p["configId"] == "engine":
                model = p["value"]
            else:
                assert p["configId"] == "reason"
                effort = p["value"]
            emit(id=rid, result=config())
        elif op == "session/prompt":
            assert not busy and p["sessionId"] == session
            busy = True
            request_id = rid
            text = p["prompt"][0]["text"]
            message = f"u{rid}"
            state("idle", stopReason="end_turn")  # Initial snapshot.
            state("running")
            if text == "hook":
                emit(id=rid, error={"code": -32602, "message": "rejected"})
                continue
            if text == "held":
                continue
            if text != "ack-last":
                emit(id=rid, result={"messageId": message})
            update(
                "user_message_chunk", messageId="wrong" if text == "mismatch" else message, content=part(text)
            )
            if text in ("permission", "withdraw"):
                state("requires_action")
                emit(
                    id="ask",
                    method="session/request_permission",
                    params={
                        "title": "Review",
                        "sessionId": session,
                        "options": [{"kind": "reject_once", "name": "No", "optionId": "no"}],
                    },
                )
                if text == "withdraw":
                    for key in (1, "ask", "ask"):
                        emit(method="$/cancel_request", params={"requestId": key})
                continue
            if text == "hold":
                continue
            if mode == "v2-usage":
                if text == "clear":
                    update("usage_update", size=None, cost=None)
                else:
                    update("usage_update", used=12)
            if text == "failure":
                state("idle", stopReason="error", error={"code": -32000, "message": "login"})
            elif text == "unknown":
                state("unknown")
            else:
                update("agent_message_chunk", messageId=f"a{rid}", content=part("replace"))
                update("agent_message_chunk", messageId=f"b{rid}", content=part(text))
                update("agent_message", messageId=f"a{rid}", content=[part("one")])
                update("agent_thought_chunk", messageId=f"a{rid}", content=part("PRIVATE"))
                update("agent_message_chunk", messageId=f"a{rid}", content=part(" "))
                update(
                    "plan_update",
                    planId="p",
                    type="plan",
                    entries=[{"status": "completed", "content": "PRIVATE"}, {"status": "in_progress"}],
                )
                update(
                    "tool_call_update",
                    toolCallId="t1",
                    status="completed",
                    rawInput={"secret": "PRIVATE"},
                    title="Check file",
                )
                state("idle", **({} if text == "no-reason" else {"stopReason": "end_turn"}))
                if text == "ack-last":
                    time.sleep(0.03)
                    emit(id=rid, result={"messageId": message})
            busy = False
        elif op == "session/cancel":
            assert busy and rid is None
            if text == "held":
                emit(id=request_id, error={"code": -32800, "message": "cancelled"})
            state("idle", stopReason="cancelled")
            busy = False
        elif rid == "ask":
            if text == "withdraw":
                assert m["result"]["outcome"]["outcome"] == "cancelled"
            else:
                assert m["result"]["outcome"]["optionId"] == "no"
            state("running")
            state("idle", stopReason="end_turn")
            busy = False
        else:
            raise AssertionError(op)


if mode.startswith("v2"):
    v2()
    sys.exit(0)


for line in sys.stdin:
    m = json.loads(line)
    assert m["jsonrpc"] == "2.0"
    op, params, rid = m.get("method"), m.get("params", {}), m.get("id")
    if op == "initialize":
        assert (
            params["clientCapabilities"] == {}
            and params["protocolVersion"] == 2
            and params["capabilities"] == {}
        )
        emit(
            id=rid,
            result={
                "protocolVersion": 3 if mode == "wrong" else 1,
                "agentCapabilities": {"loadSession": mode != "fresh"},
            },
        )
    elif op in ("session/new", "session/load"):
        assert params["cwd"] == os.getcwd() and params["mcpServers"] == []
        if mode == "unopened":
            Path("unopened").write_text(os.environ["PAI_SESSION"])
            assert not sys.stdin.readline()  # Daemon interrupted during setup.
            break
        if mode == "usage":
            update("usage_update", used=999 if op == "session/load" else 6, size=4096)
        config = {"configOptions": options()} if mode in ("options", "ignored") else {}
        if mode == "legacy":
            config = {
                "models": {
                    "currentModelId": model,
                    "availableModels": [{"modelId": "small"}, {"modelId": "large"}],
                },
                "configOptions": [
                    {
                        "id": "reasoning_effort",
                        "type": "select",
                        "currentValue": effort,
                        "options": [{"value": "low"}, {"value": "high"}],
                    }
                ],
            }
        if mode == "ambiguous":
            config = {"configOptions": options() + [dict(options()[1], id="also_model")]}
        if mode == "collision":
            config = {"configOptions": options() + [dict(options()[0], id="engine")]}
        if mode in ("authentication", "quota", "opaque"):
            err: dict[str, object] = {
                "code": -32000 if mode == "authentication" else -32603,
                "message": "quota login",
            }
            if mode == "quota":
                err["data"] = {"code": "insufficient_quota"}
            emit(id=rid, error=err)
            continue
        if op == "session/load":
            assert mode != "fresh" and params["sessionId"] == session
            chunk("old replay")
            if mode == "lost":
                emit(id=rid, error={"code": -32002, "message": "missing session"})
                continue
            emit(id=rid, result={"sessionId": "other"} if mode == "swapped" else config)
        else:
            emit(id=rid, result={"sessionId": session, **config})
        if mode == "pending":
            continue
        if mode == "empty":
            update("available_commands_update", availableCommands=[])
            continue
        if mode == "late":
            time.sleep(0.2)
        if op == "session/load" and mode == "silent":
            continue
        if op == "session/load":
            time.sleep(0.035)
        update("available_commands_update", availableCommands=[{"name": "echo", "description": "Echo"}])
    elif op == "session/set_model":
        assert mode == "legacy" and params == {"sessionId": session, "modelId": "large"}
        model = "large"
        emit(id=rid, result={})
    elif op == "session/set_config_option" and mode == "legacy":
        assert params["configId"] == "reasoning_effort"
        effort = params["value"]
        emit(
            id=rid,
            result={
                "configOptions": [
                    {
                        "id": "reasoning_effort",
                        "type": "select",
                        "currentValue": effort,
                        "options": [{"value": "low"}, {"value": "high"}],
                    }
                ]
            },
        )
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
        if mode == "marker":
            if "PAI_" in text:
                Path("marker").write_text(text.split()[-1])
            finish(Path("marker").read_text())
            continue
        if text in ("hold", "revoke", "ignore-cancel"):
            continue
        if mode == "usage":
            update(
                "usage_update",
                size=4096,
                used=20,
                cost={"amount": 2, "currency": "credits", "_meta": "PRIVATE"},
            )
            update("usage_update", used=-1, size=1000)
            emit(
                method="session/update",
                params={
                    "sessionId": "other",
                    "update": {"sessionUpdate": "usage_update", "used": 300, "size": 1000},
                },
            )
        if text == "crash":
            sys.exit(10)
        if text == "broken":
            print("bad frame", flush=True)
            continue
        if text == "config-change" and mode == "legacy":
            update("config_option_update", configOptions=[])
            finish("changed")
        elif text == "config-change":
            effort = "low"
            update("config_option_update", configOptions=options())
            finish("changed")
        elif mode in ("options", "legacy"):
            finish(model + "/" + effort)
        elif text == "wrong-id":
            emit(id=rid + 1, result={"stopReason": "end_turn"})
        elif text in ("unicode-result", "partial-result"):
            # Vary byte offsets across block boundaries, including JSON
            # escapes that expand when Pai serializes the response.
            for i in range(6):
                chunk("a" + ('派🚀e\u0301\n\t"\\\x01' + str(i)) * 8192)
            finish(reason="end_turn" if text == "unicode-result" else "max_tokens")
        elif text == "varied-result":
            # More distinct characters than a window's escape cache can hold.
            alphabet = "".join(chr(0x4E00 + i) for i in range(4096))
            for _ in range(8):
                chunk(alphabet * 8)
            finish()
        elif text.startswith("large:"):
            for i in range(6):
                chunk((text + "/" + str(i)).ljust(131072, "x"))
            finish()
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
                "options": [
                    {"optionId": kind, "kind": kind, "name": kind}
                    for kind in ("allow_once", "reject_once", "allow_always")
                ],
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
        elif text == "marked":
            chunk("Investigating...[[pai-")
            finish("final]]\nVerified")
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
        elif text == "quota-banner":
            chunk("partial progress\n")
            finish(
                "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h3m20s.\n"
            )
        elif text == "quota-banner-emoji":
            chunk("\n⚠️ Individual quota reached. Resets in 2m.\n")
            finish("\n")
        elif text == "quota-prose":
            finish("Review note:\n⚠ Individual quota reached. should not fail normal prose.")
        elif text == "quota-midline":
            chunk("Error: ")
            finish("⚠ Individual quota reached.")
        elif text == "quota-then-tool":
            chunk("\n⚠ Individual quota reached. Resets in 1m.\n")
            update("tool_call", toolCallId="t-after", status="in_progress", title="check")
            finish()
        elif text == "quota-then-text":
            chunk("\n⚠ Individual quota reached. Resets in 1m.\n")
            finish("Recovered answer")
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
    time.sleep(0.035)
    Path(session + ".saved").touch()
