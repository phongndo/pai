"""Deterministic stdio peers for the three built-in protocols. Never run tools."""
import json
import os
from pathlib import Path
import sys
import time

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


def codex():
    assert argv == ["app-server"]
    init = receive()
    assert init["method"] == "initialize"
    out(id=init["id"], result=dict(userAgent="codex/fixture"))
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
    out(id=m["id"], result=dict(thread=dict(id=sid, forkedFromId=origin, status=dict(type="idle"), cwd=cwd),
                               cwd=cwd, model=p.get("model", "first"), reasoningEffort="high"))
    m = receive()
    assert m["method"] == "model/list"
    out(id=m["id"], result=dict(data=[dict(model="first", supportedReasoningEfforts=[
        dict(reasoningEffort="high")])]))
    while True:
        m = receive()
        assert m["method"] == "turn/start" and m["params"]["threadId"] == sid
        text = m["params"]["input"][0]["text"]
        turn = str(m["id"])
        ids = dict(threadId=sid, turnId=turn)
        if text == "hold":
            time.sleep(.08)
        out(id=m["id"], result=dict(turn=dict(id=turn, status="inProgress")))
        out(method="turn/started", params=dict(threadId=sid, turn=dict(id=turn)))
        if text == "crash":
            sys.exit()
        if text == "hold":
            stop = receive()
            assert stop["method"] == "turn/interrupt" and stop["params"] == ids
            out(id=stop["id"], result={})
            out(method="turn/completed", params=dict(threadId=sid, turn=dict(id=turn, status="interrupted")))
            continue
        if text == "approve":
            out(method="item/commandExecution/requestApproval", id=7, params=dict(**ids, command="PRIVATE"))
            assert receive() == dict(id=7, result=dict(decision="accept"))
        out(method="item/completed", params=dict(**ids, item=dict(type="commandExecution", id="t", command="PRIVATE")))
        out(method="thread/tokenUsage/updated", params=dict(**ids, tokenUsage=dict(total=dict(inputTokens=80, outputTokens=9))))
        out(method="item/completed", params=dict(**ids, item=dict(type="agentMessage", text="echo " + text)))
        out(method="item/completed", params=dict(**ids, item=dict(type="agentMessage", text="PRIVATE", phase="commentary")))
        if text == "quota":
            end = dict(id=turn, status="failed", error=dict(message="quota", codexErrorInfo="usageLimitExceeded"))
        else:
            end = dict(id="wrong" if text == "mismatch" else turn, status="completed")
        out(method="turn/completed", params=dict(threadId=sid, turn=end))


def claude():
    assert arg("--permission-prompt-tool", "") == "stdio"
    session = arg("--resume", arg("--session-id", ""))
    assert session and all("dangerous" not in flag for flag in argv)
    while True:
        m = receive()
        if m["type"] == "control_request":
            op = m["request"]["subtype"]
            data = dict(initialize=dict(session_state="idle", commands=[dict(name="audit")],
                                        models=[dict(resolvedModel="first", supportedEffortLevels=["high"])]),
                        get_settings=dict(applied=dict(model="first", effort="high")), interrupt={})[op]
            out(type="control_response", response=dict(request_id=m["request_id"], subtype="success", response=data))
            if op == "interrupt":
                out(type="result", session_id=session, subtype="error_during_execution", is_error=True)
            continue
        assert m["type"] == "user" and m["session_id"] == session
        text = m["message"]["content"]
        if text == "hold":
            continue
        if text == "crash":
            sys.exit()
        if text == "approve":
            out(type="control_request", request_id="tool", request=dict(subtype="can_use_tool", tool_name="Bash",
                input={"command": "PRIVATE"}, permission_suggestions=["always"]))
            reply = receive()["response"]["response"]
            assert reply == dict(behavior="allow", updatedInput={"command": "PRIVATE"})
        if text == "login":
            out(type="assistant", error="authentication_failed", message={"content": []})
        out(type="result", session_id=session, is_error=text == "login", subtype="success",
            stop_reason="end_turn", result="echo " + text, usage=dict(input_tokens=80, output_tokens=9))


def pi():
    assert argv[:2] == ["--mode", "rpc"] and arg("--session", sid) == sid
    while True:
        m = receive()
        op = m["type"]

        def reply(**data):
            out(type="response", command=op, id=m["id"], success=True, data=data)

        if op == "get_state":
            reply(sessionId=sid, sessionFile="file", isCompacting=False, isStreaming=False, pendingMessageCount=0,
                  model=dict(provider="local", id="first"), thinkingLevel="high")
        elif op == "get_commands":
            reply(commands=[dict(name="audit", sourceInfo=dict(path="PRIVATE"))])
        elif op == "get_available_models":
            reply(models=[dict(provider="local", id="first", headers={"raw": "PRIVATE"})])
        elif op == "abort":
            reply()
            out(type="agent_settled", aborted=True)
        elif op == "prompt":
            text = m["message"]
            if text != "early":
                reply(disposition="started")
            if text == "crash":
                sys.exit()
            if text == "hold":
                continue
            out(type="extension_ui_request", id="dialog", method="confirm", title="Always allow?")
            assert receive() == dict(type="extension_ui_response", id="dialog", cancelled=True)
            out(type="message_end", message=dict(role="assistant", stopReason="error"))
            out(type="agent_end")
            out(type="message_end", message=dict(role="assistant", stopReason="stop",
                content=[dict(type="thinking", text="PRIVATE"), dict(type="text", text="echo " + text)],
                usage=dict(input=80, output=9)))
            out(type="agent_settled", aborted=False)
            if text == "early":
                reply(disposition="started")
        else:
            raise AssertionError(m)


{"codex": codex, "claude": claude, "pi": pi}[kind]()
