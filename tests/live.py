"""Opt-in smoke test for real, locally installed ACP servers. No auto-approval."""
import argparse
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import tempfile


def classify(data):
    # Never echo raw adapter output, request details or provider errors.
    message = " ".join(str(data.get(k, "")) for k in ("reason", "error", "result")).lower()
    for label, terms in [
        ("authentication", ("auth", "login", "log in", "api key", "sign in", "api_key", "credentials")),
        ("quota", ("rate limit", "quota", "credits", "429")),
        ("timeout", ("timed out", "deadline")),
        ("protocol", ("protocolversion", "invalid acp")),
        ("disconnected", ("disconnect",)),
        ("missing executable", ("executable", "not installed")),
    ]:
        if any(term in message for term in terms):
            return label
    return data.get("status", "failed")


def check(exe, launch, prompt, model, effort):
    report = {"harness": launch[0]}
    with tempfile.TemporaryDirectory(prefix="pai-live-") as tmp:
        root = Path(tmp)
        project = root / "project"
        project.mkdir()
        state = root / "state"
        env = dict(os.environ, PAI_HOME=str(state), PAI_SESSION="", PAI_PARENT="")

        def call(*args):
            p = subprocess.run([exe, "--json", *args], cwd=project, env=env, text=True,
                               capture_output=True, timeout=75)
            return p.returncode, json.loads(p.stdout)

        marker = "PAI_" + secrets.token_hex(4)

        def ask(text):
            code, sent = call("send", sid, text)
            if code:
                return classify(sent)
            ref = sent["ref"]
            code, done = call("wait", ref, "--timeout", "50")
            if code in (4, 6):
                call("stop", ref)
                call("wait", ref, "--timeout", "8")
                return "permission" if code == 6 else "timeout"
            if code:
                return classify(done)
            turn = call("read", ref)[1]["turns"][0]
            if turn["result"].strip() == marker:
                return "ok"
            reason = classify(turn)
            return "unexpected answer" if reason == "done" else reason

        try:
            flags = []
            if model:
                flags.extend(["--model", model])
            if effort:
                flags.extend(["--effort", effort])
            code, created = call("new", *launch, *flags)
            if code:
                report["new"] = classify(created)
                return report
            sid = created["id"]
            report["new"] = "ok"
            for key, requested in [("model", model), ("effort", effort)]:
                if requested:
                    report[key] = created.get(key)
                    if report[key] != requested:
                        report["error"] = "unconfirmed " + key
                        call("stop", sid, "--close")
                        return report
            if prompt:
                report["prompt"] = ask(f"Protocol check. No tools or changes. Reply with exactly {marker}")
            code, commands = call("read", sid, "--commands")
            if not code:
                report["commands_seen"] = len(commands["commands"])
            code, closed = call("stop", sid, "--close")
            if code:
                report["close"] = classify(closed)
            elif created["can_load"] == "1":
                code, loaded = call("send", sid, "--resume")
                if code:
                    report["load"] = classify(loaded)
                elif loaded["native"] != created["native"]:
                    report["load"] = "ID changed"
                elif ((model and loaded.get("model") != model) or
                      (effort and loaded.get("effort") != effort)):
                    report["load"] = "settings changed"
                    call("stop", sid, "--close")
                else:
                    report["load"] = "ok"
                    if report.get("prompt") == "ok":
                        report["recall"] = ask("No tools or changes. Repeat your previous reply exactly.")
                    call("stop", sid, "--close")
            else:
                report["load"] = "unsupported"
        except (subprocess.TimeoutExpired, json.JSONDecodeError, KeyError) as exc:
            report["error"] = type(exc).__name__
        finally:
            lock = state / "daemon.lock"
            if lock.exists():
                try:
                    os.kill(int(lock.read_text()), signal.SIGTERM)
                except ProcessLookupError:
                    pass
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prompt", action="store_true", help="send up to two real, potentially billable prompts")
    parser.add_argument("--model")
    parser.add_argument("--effort")
    parser.add_argument("pai", type=Path)
    parser.add_argument("names", nargs="+")
    args = parser.parse_args()
    failed = False
    for name in args.names:
        result = check(str(args.pai.resolve()), [name], args.prompt, args.model, args.effort)
        print(json.dumps(result), flush=True)
        failed |= (result.get("new") != "ok" or "error" in result or "close" in result or
                   result.get("load") not in ("ok", "unsupported") or
                   (args.prompt and result.get("prompt") != "ok") or
                   result.get("recall", "ok") != "ok")
    raise SystemExit(int(failed))
