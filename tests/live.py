"""Opt-in conformance test for real, locally installed harnesses. No auto-approval."""

import argparse
import json
import os
import secrets
import signal
import subprocess
import tempfile
from pathlib import Path


def classify(data):
    # Never parse free text or expose native session IDs, commands or diagnostics.
    err = data["error"]
    assert isinstance(err["retryable"], bool)
    return err["code"]


def check(exe, launch, prompt, model, effort, custom=None):
    report = {"harness": launch[0]}
    with tempfile.TemporaryDirectory(prefix="pai-live-") as tmp:
        root = Path(tmp)
        project = root / "project"
        project.mkdir()
        state = root / "state"
        if custom:
            state.mkdir(mode=0o700)
            (state / "harnesses.json").write_text(json.dumps({launch[0]: custom}))
        env = dict(os.environ, PAI_HOME=str(state), PAI_SESSION="", PAI_PARENT="")

        def call(*args):
            p = subprocess.run(
                [exe, "--json", *args],
                cwd=project,
                env=env,
                text=True,
                capture_output=True,
                check=False,
                timeout=75,
            )
            data = json.loads(p.stdout)
            if p.returncode not in (0, 6):
                classify(data)
            return p.returncode, data

        marker = "PAI_" + secrets.token_hex(4)

        def ask(text):
            key = secrets.token_hex(8)
            code, sent = call("send", sid, "--key", key, text)
            if code:
                return classify(sent)
            ref = sent["ref"]
            assert call("send", sid, "--key", key, text)[1]["ref"] == ref
            code, done = call("wait", ref, "--timeout", "50")
            if code in (4, 6):
                call("stop", ref)
                call("wait", ref, "--timeout", "8")
                return "permission" if code == 6 else "timeout"
            turn = call("read", ref)[1]["turns"][0]
            assert turn["ref"] == ref and turn["status"] == done["status"]
            terminal = next(
                e for e in call("read", ref, "--events")[1]["events"] if e["type"] == "completion"
            )
            assert terminal["type"] == "completion" and terminal["data"]["status"] == done["status"]
            if code:
                assert classify(turn) == classify(done)
                return classify(done)
            return "ok" if turn["result"].strip() == marker else "unexpected_answer"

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
            caps = call("read", sid, "--capabilities")[1]
            assert caps["live"] and caps["id"] == sid and caps["driver"] == created["driver"]
            if caps["driver"] == "acp":
                assert caps["protocol"] in (1, 2)
            else:
                assert caps["protocol"] is None
            assert (
                caps["permissions"] == ("native_policy" if caps["driver"] == "pi" else "operator_once")
                and caps["cancel"] == "supported"
            )
            assert (caps["resume"] == "supported") == (created["can_load"] == "1")
            report.update({k: caps[k] for k in ("driver", "protocol", "model_selection", "effort_selection")})
            config = call("read", sid, "--config")[1]
            assert all(o["category"] in ("model", "thought_level") for o in config["options"])
            assert all(config[k] == created[k] for k in ("model", "effort"))
            for key, requested in [("model", model), ("effort", effort)]:
                if requested:
                    report[key] = created.get(key)
                    if report[key] != requested:
                        report["error"] = "unconfirmed " + key
                        call("stop", sid, "--close")
                        return report
            if prompt:
                report["prompt"] = ask(f"Protocol check. No tools or changes. Reply with exactly {marker}")
            code, commands = call("wait", sid, "--commands", "--timeout", "2")
            if code == 4:
                report["commands"] = "pending"
            elif code:
                report["commands"] = classify(commands)
            else:
                assert commands["availability"] == ("supported" if commands["commands"] else "unsupported")
                report["commands"] = len(commands["commands"])
            code, closed = call("stop", sid, "--close")
            if code:
                report["close"] = classify(closed)
            elif caps["resume"] == "supported":
                offline = call("read", sid, "--capabilities")[1]
                assert not offline["live"] and offline["commands"] == "unknown"
                code, loaded = call("send", sid, "--resume")
                if code:
                    report["load"] = classify(loaded)
                elif loaded["native"] != created["native"]:
                    report["load"] = "ID changed"
                elif (model and loaded.get("model") != model) or (effort and loaded.get("effort") != effort):
                    report["load"] = "settings changed"
                    call("stop", sid, "--close")
                else:
                    assert call("read", sid, "--capabilities")[1]["live"]
                    report["load"] = "ok"
                    if report.get("prompt") == "ok":
                        report["recall"] = ask("No tools or changes. Repeat your previous reply exactly.")
                    assert call("stop", sid, "--close")[0] == 0
            else:
                report["load"] = "unsupported"
        except (subprocess.TimeoutExpired, json.JSONDecodeError, KeyError, AssertionError, TypeError) as exc:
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
    parser.add_argument(
        "--prompt", action="store_true", help="send up to two real, potentially billable prompts"
    )
    parser.add_argument("--driver", choices=["native", "acp"], help="require one driver family")
    parser.add_argument("--model")
    parser.add_argument("--effort")
    parser.add_argument("pai", type=Path)
    parser.add_argument("--installed", action="store_true", help="check every executable discovered on PATH")
    parser.add_argument("names", nargs="*")
    args = parser.parse_args()
    if args.installed == bool(args.names):
        parser.error("select --installed or list harnesses")
    exe = str(args.pai.resolve())
    catalog = json.loads(subprocess.check_output([exe, "--json", "ls", "--harnesses"]))["harnesses"]
    custom = {h["name"]: h["argv"] for h in catalog if h["custom"]}
    names = [h["name"] for h in catalog if h["installed"]] if args.installed else args.names
    if not names:
        parser.error("no installed harnesses found")
    failed = False
    for name in names:
        launch = [name, "--driver", args.driver] if args.driver else [name]
        result = check(exe, launch, args.prompt, args.model, args.effort, custom.get(name))
        print(json.dumps(result), flush=True)
        failed |= (
            result.get("new") != "ok"
            or "error" in result
            or "close" in result
            or result.get("load") not in ("ok", "unsupported")
            or (args.prompt and result.get("prompt") != "ok")
            or result.get("recall", "ok") != "ok"
        )
    raise SystemExit(int(failed))
