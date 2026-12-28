// Installed by pai. Local lifecycle observations only.
import { spawn } from "node:child_process"
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

export default function (pi: ExtensionAPI) {
  if (process.env.PAI_SESSION || process.env.PAI_HOOK) return
  const events = [
    ["session_start", "SessionStart"],
    ["agent_settled", "Stop"],
    ["session_compact", "PostCompact"],
    ["session_shutdown", "SessionEnd"],
  ] as const
  for (const [name, hook_event_name] of events) {
    pi.on(name, async (_, ctx) => {
      try {
        const cwd = ctx.cwd
        const session_id = ctx.sessionManager.getSessionId()
        const input = JSON.stringify({ cwd, session_id, hook_event_name })
        await new Promise<void>(resolve => {
          const child = spawn("pai", ["hook", "ingest", "pi", hook_event_name], {
            cwd, timeout: 3500, stdio: ["pipe", "ignore", "ignore"],
          })
          child.on("error", () => resolve())
          child.on("close", () => resolve())
          child.stdin.on("error", () => {})
          child.stdin.end(input)
        })
      } catch { /* A missing observer must never interfere with Pi. */ }
    })
  }
}
