"""Local, opt-in accounting for completed agy turns. Print only counters by default."""

import argparse
import json
import re
import subprocess
from pathlib import Path
from uuid import UUID

COUNTERS = ("input_tokens", "cache_read_tokens", "output_tokens")


def reconcile(path: Path, prompt: str, result: str) -> tuple[dict, str]:
    # Match a single request inside the exact native session. A repeated
    # prompt, partial write or incomplete set of reports is ambiguous.
    active = False
    matches = 0
    final = ""
    totals = dict.fromkeys(COUNTERS, 0)
    seen = set()
    with path.open("rb") as stream:
        while line := stream.readline(8 * 1024 * 1024):
            if not line.endswith(b"\n"):
                raise ValueError("oversized or incomplete record")
            row = json.loads(line)
            if not isinstance(row, dict):
                raise TypeError("invalid record")
            if row["type"] == "USER_INPUT":
                active = row["content"].startswith(f"<USER_REQUEST>\n{prompt}\n</USER_REQUEST>")
                matches += int(active)
            elif active and row["type"] == "PLANNER_RESPONSE":
                step = row["step_index"]
                if row.get("status") != "DONE" or type(step) is not int or step in seen:
                    raise ValueError("unconfirmed response")
                seen.add(step)
                final = "" if row.get("tool_calls") else row.get("content", "")
                for key in COUNTERS:
                    value = row[key]
                    if type(value) is not int or value < 0:
                        raise ValueError("invalid count")
                    totals[key] += value
    if matches != 1 or not seen:
        raise ValueError("ambiguous or missing request")
    # A valid prefix may still be missing the last response. Confirm
    # the recorded answer before treating these counters as a turn.
    if not isinstance(final, str) or not final.strip() or not result.rstrip().endswith(final.rstrip()):
        raise ValueError("missing or mismatched final answer")
    return {"scope": "turn", "source": "agy_transcript", "reports": len(seen), **totals}, final.rstrip()


def usage(pai: str, ref: str) -> tuple[dict, str]:
    if not re.fullmatch(r"(?:[a-f0-9]{16}|@[a-zA-Z0-9._-]{1,64}):[1-9][0-9]*", ref):
        raise ValueError("expected a local exact ref")
    data = json.loads(subprocess.check_output([pai, "--json", "read", ref], timeout=30))
    (turn,) = data["turns"]
    if data["driver"] != "acp" or turn["status"] != "done" or turn["pruned"] or turn["prompt_truncated"]:
        raise ValueError("expected a completed ACP turn")
    native = str(UUID(data["native"]))
    root = Path.home() / ".gemini" / "antigravity-cli" / "brain"
    path = root / native / ".system_generated" / "logs" / "transcript_full.jsonl"
    if not path.resolve().is_relative_to(root.resolve() / native):
        raise ValueError("unexpected transcript location")
    return reconcile(path, turn["prompt"], turn["result"])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pai", default="pai")
    parser.add_argument(
        "--brief", action="store_true", help="include up to 1 KiB from the verified final response"
    )
    parser.add_argument("refs", nargs="+")
    args = parser.parse_args()
    items = []
    for ref in args.refs:
        try:
            sample, final = usage(args.pai, ref)
        except (ValueError, AttributeError, KeyError, TypeError, OSError, subprocess.SubprocessError):
            items.append({"ref": ref, "usage": None})
            continue
        item = {"ref": ref, "usage": sample}
        if args.brief:
            raw = final.encode()
            item.update(
                brief=raw[:1024].decode(errors="ignore"), truncated=len(raw) > 1024, projection="agy_final"
            )
        items.append(item)
    print(json.dumps({"items": items}))
    return int(any(item["usage"] is None for item in items))


if __name__ == "__main__":
    raise SystemExit(main())
