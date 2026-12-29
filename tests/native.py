"""Deterministic stdio peers for the three built-in protocols. Never run tools."""

import json
import os
import sys
import time
from pathlib import Path

kind = Path(sys.argv[0]).name
sid = os.environ["PAI_SESSION"]
argv = sys.argv[1:]


def out(**fields):
    print(json.dumps(fields), flush=True)


def receive():
    raw = sys.stdin.readline()
    if not raw:
        sys.exit()
    return json.loads(raw)


def arg(flag, default):
    return argv[argv.index(flag) + 1] if flag in argv else default


def tools(text, **ids):
    # A burst uses real driver frames. Short runs exercise the boundary
    # with a request, answer or abrupt disconnect in the integration suite.
    if text not in ("burst", "approve", "crash", "ask", "bad-progress"):
        return
    frames = []
    for i in range(2000 if text == "burst" else 2):
        tool = f"t{i}"
        if kind == "codex":
            item = {"type": "commandExecution", "id": tool}
            for phase in ("started", "completed"):
                frames.append({"method": f"item/{phase}", "params": dict(**ids, item=item)})
        elif kind == "claude":
            use = {"type": "tool_use", "id": tool, "name": "Bash"}
            result = {"type": "tool_result", "tool_use_id": tool}
            frames.append(dict(type="assistant", **ids, message={"content": [use]}))
            frames.append(dict(type="user", **ids, message={"content": [result]}))
        else:
            for phase in ("start", "end"):
                frames.append({"type": f"tool_execution_{phase}", "toolCallId": tool, "toolName": "bash"})
    if text == "bad-progress":
        frames.append({})
    sys.stdout.write("".join(json.dumps(f) + "\n" for f in frames))
    sys.stdout.flush()


def codex():
    assert argv == ["app-server"]
    init = receive()
    assert init["method"] == "initialize"
    out(id=init["id"], result={"userAgent": "codex/fixture"})
    assert receive()["method"] == "initialized"
    m = receive()
    p = m["params"]
    assert p["cwd"] == os.getcwd() and not {"sandbox", "approvalPolicy"} & p.keys()
    origin = None
    if m["method"] == "thread/fork":
        origin = p["threadId"]
        assert origin != sid and p["excludeTurns"]
    elif m["method"] == "thread/resume":
        assert p["threadId"] == sid and p["excludeTurns"]
    else:
        assert m["method"] == "thread/start"
    cwd = "/" if p.get("model") == "other-cwd" else os.getcwd()
    out(
        id=m["id"],
        result={
            "thread": {"id": sid, "forkedFromId": origin, "status": {"type": "idle"}, "cwd": cwd},
            "cwd": cwd,
            "model": p.get("model", "first"),
            "reasoningEffort": "high",
        },
    )
    m = receive()
    assert m["method"] == "account/read" and m["params"] == {"refreshToken": False}
    out(id=m["id"], result={"requiresOpenaiAuth": True, "account": {"type": "chatgpt", "email": "PRIVATE"}})
    m = receive()
    assert m["method"] == "model/list"
    out(
        id=m["id"],
        result={"data": [{"model": "first", "supportedReasoningEfforts": [{"reasoningEffort": "high"}]}]},
    )
    while True:
        m = receive()
        if m["method"] == "thread/compact/start":
            assert m["params"] == {"threadId": sid}
            turn = str(m["id"])
            out(id=m["id"], result={})
            out(method="turn/started", params={"threadId": sid, "turn": {"id": turn}})
            out(
                method="turn/completed", params={"threadId": sid, "turn": {"id": turn, "status": "completed"}}
            )
            continue
        assert m["method"] == "turn/start" and m["params"]["threadId"] == sid
        text = m["params"]["input"][0]["text"]
        turn = str(m["id"])
        ids = {"threadId": sid, "turnId": turn}
        if text == "hold":
            time.sleep(0.08)
        out(id=m["id"], result={"turn": {"id": turn, "status": "inProgress"}})
        out(method="turn/started", params={"threadId": sid, "turn": {"id": turn}})
        tools(text, **ids)
        if text == "crash":
            sys.exit()
        if text == "hold":
            stop = receive()
            assert stop["method"] == "turn/interrupt" and stop["params"] == ids
            out(id=stop["id"], result={})
            out(
                method="turn/completed",
                params={"threadId": sid, "turn": {"id": turn, "status": "interrupted"}},
            )
            continue
        if text in ("ask", "secret", "cancel-question"):
            questions = [
                {
                    "id": str(n),
                    "header": "choice",
                    "question": "PRIVATE",
                    "isSecret": text == "secret",
                    "options": [{"label": "Yes", "description": "a"}, {"label": "No", "description": "b"}],
                }
                for n in range(2)
            ]
            out(
                method="item/tool/requestUserInput",
                id="q",
                params=dict(**ids, questions=questions, itemId="i", isBlocking=True),
            )
            expected = {} if text != "ask" else {"0": {"answers": ["No"]}, "1": {"answers": ["Yes"]}}
            assert receive() == {"id": "q", "result": {"answers": expected}}
            if text == "cancel-question":
                stop = receive()
                assert stop["method"] == "turn/interrupt"
                out(id=stop["id"], result={})
                out(
                    method="turn/completed",
                    params={"threadId": sid, "turn": {"id": turn, "status": "interrupted"}},
                )
                continue
        if text in ("steer", "reject-steer"):
            out(method="item/started", params=dict(**ids, item={"type": "commandExecution", "id": "ready"}))
            control = receive()
            assert control["method"] == "turn/steer"
            assert control["params"] == {
                "threadId": sid,
                "expectedTurnId": turn,
                "input": [{"type": "text", "text": "redirect", "text_elements": []}],
            }
            if text == "steer":
                out(id=control["id"], result={"turnId": turn})
            else:
                out(id=control["id"], error={"code": -32000, "message": "refused"})
        if text == "approve":
            out(method="item/commandExecution/requestApproval", id=7, params=dict(**ids, command="PRIVATE"))
            assert receive() == {"id": 7, "result": {"decision": "accept"}}
        if text != "burst":
            out(
                method="item/completed",
                params=dict(**ids, item={"type": "commandExecution", "id": "t", "command": "PRIVATE"}),
            )
        if text == "follow":
            out(
                method="thread/tokenUsage/updated",
                params=dict(**ids, tokenUsage={"total": {"inputTokens": 70, "outputTokens": 5}}),
            )
        out(
            method="thread/tokenUsage/updated",
            params=dict(
                **ids,
                tokenUsage={
                    "total": {"inputTokens": 80, "outputTokens": 9, "cachedInputTokens": 27},
                    "last": {"totalTokens": 72},
                    "modelContextWindow": 4000,
                },
            ),
        )
        out(
            method="item/completed", params=dict(**ids, item={"type": "agentMessage", "text": "echo " + text})
        )
        out(
            method="item/completed",
            params=dict(**ids, item={"type": "agentMessage", "text": "PRIVATE", "phase": "commentary"}),
        )
        if text == "quota":
            end = {
                "id": turn,
                "status": "failed",
                "error": {"message": "quota", "codexErrorInfo": "usageLimitExceeded"},
            }
        else:
            end = {"id": "wrong" if text == "mismatch" else turn, "status": "completed"}
        out(method="turn/completed", params={"threadId": sid, "turn": end})


def claude():
    assert arg("--permission-prompt-tool", "") == "stdio"
    session = arg("--resume", arg("--session-id", ""))
    assert session and all("dangerous" not in flag for flag in argv)
    while True:
        m = receive()
        if m["type"] == "control_request":
            op = m["request"]["subtype"]
            data = {
                "initialize": {
                    "session_state": "idle",
                    "commands": [{"name": "audit"}],
                    "models": [{"resolvedModel": "first", "supportedEffortLevels": ["high"]}],
                },
                "get_settings": {"applied": {"model": "first", "effort": "high"}},
                "interrupt": {},
            }[op]
            out(
                type="control_response",
                response={"request_id": m["request_id"], "subtype": "success", "response": data},
            )
            if op == "interrupt":
                out(type="result", session_id=session, subtype="error_during_execution", is_error=True)
            continue
        assert m["type"] == "user" and m["session_id"] == session
        text = m["message"]["content"]
        tools(text, session_id=session)
        if text == "hold":
            continue
        if text == "crash":
            sys.exit()
        if text == "ask":
            questions = [
                {
                    "header": "choice",
                    "question": "PRIVATE",
                    "multiSelect": False,
                    "options": [{"label": "Yes"}, {"label": "No"}],
                }
            ]
            out(
                type="control_request",
                request_id="q",
                request={
                    "subtype": "can_use_tool",
                    "tool_name": "AskUserQuestion",
                    "input": {"questions": questions},
                },
            )
            assert receive()["response"]["response"] == {
                "behavior": "allow",
                "updatedInput": {"questions": questions, "answers": {"PRIVATE": "No"}},
            }
        if text == "approve":
            out(
                type="control_request",
                request_id="tool",
                request={
                    "subtype": "can_use_tool",
                    "tool_name": "Bash",
                    "input": {"command": "PRIVATE"},
                    "permission_suggestions": ["always"],
                },
            )
            reply = receive()["response"]["response"]
            assert reply == {"behavior": "allow", "updatedInput": {"command": "PRIVATE"}}
        if text == "login":
            out(type="assistant", error="authentication_failed", message={"content": []})
        out(
            type="result",
            session_id=session,
            is_error=text == "login",
            subtype="success",
            stop_reason="end_turn",
            result="echo " + text,
            usage={"input_tokens": 80, "output_tokens": 9, "cache_read_input_tokens": 27},
        )


def pi():
    assert argv[:2] == ["--mode", "rpc"] and arg("--session", sid) == sid

    def reply(request, **data):
        out(type="response", command=request["type"], id=request["id"], success=True, data=data)

    while True:
        m = receive()
        op = m["type"]
        if op == "get_state":
            reply(
                m,
                sessionId=sid,
                sessionFile="file",
                isCompacting=False,
                isStreaming=False,
                pendingMessageCount=0,
                model={"provider": "local", "id": "first"},
                thinkingLevel="high",
            )
        elif op == "get_commands":
            reply(m, commands=[{"name": "audit", "sourceInfo": {"path": "PRIVATE"}}])
        elif op == "get_available_models":
            reply(m, models=[{"provider": "local", "id": "first", "headers": {"raw": "PRIVATE"}}])
        elif op == "get_session_stats":
            reply(m, contextUsage={"tokens": 72, "contextWindow": 4000}, secret="PRIVATE")
        elif op == "compact":
            reply(m, summary="PRIVATE", tokensBefore=100)
        elif op == "abort":
            reply(m)
            out(type="agent_settled", aborted=True)
        elif op == "prompt":
            text = m["message"]
            if text != "early":
                reply(m, disposition="started")
            tools(text)
            if text == "crash":
                sys.exit()
            if text == "hold":
                continue
            if text == "ask":
                out(
                    type="extension_ui_request",
                    id="q",
                    method="select",
                    title="PRIVATE",
                    options=["Yes", "No"],
                )
                assert receive() == {"type": "extension_ui_response", "id": "q", "value": "No"}
            out(type="extension_ui_request", id="dialog", method="confirm", title="Always allow?")
            assert receive() == {"type": "extension_ui_response", "id": "dialog", "cancelled": True}
            out(type="message_end", message={"role": "assistant", "stopReason": "error"})
            out(type="agent_end")
            if text in ("multi-usage", "too-many-reports"):
                for _ in range(1 if text == "multi-usage" else 256):
                    out(
                        type="message_end",
                        message={
                            "role": "assistant",
                            "stopReason": "toolUse",
                            "usage": {"input": 5, "output": 2},
                        },
                    )
            out(
                type="message_end",
                message={
                    "role": "assistant",
                    "stopReason": "stop",
                    "content": [
                        {"type": "thinking", "text": "PRIVATE"},
                        {"type": "text", "text": "echo " + text},
                    ],
                    "usage": {"input": 80, "output": 9},
                },
            )
            out(type="agent_settled", aborted=False)
            if text == "early":
                reply(m, disposition="started")
        else:
            raise AssertionError(m)


{"codex": codex, "claude": claude, "pi": pi}[kind]()
