#+feature dynamic-literals
package pai

import "core:encoding/json"
import "core:os"
import "core:strings"
import p "core:sys/posix"

common_events := []string{"SessionStart", "Stop", "SessionEnd", "PostCompact"}
copilot_events := []string{"sessionStart", "agentStop", "sessionEnd"}
bridge_events :: proc(target: string) -> []string {
	switch target {
	case "agy":
		return common_events[:2]
	case "fx":
		return common_events[:3]
	case "codex", "claude", "pi", "grok":
		return common_events
	case "copilot":
		return copilot_events
	}
	return nil
}

native_event :: proc(harness, name: string) -> string {
	for supported in bridge_events(harness) {
		if name != supported {continue}
		switch name {
		case "SessionStart", "sessionStart":
			return "native.started"
		case "Stop", "agentStop":
			return "native.stopped"
		case "SessionEnd", "sessionEnd":
			return "native.ended"
		case "PostCompact":
			return "native.compacted"
		}
	}
	return ""
}

// A lifecycle observer must not inject a prompt, block a tool or inherit
// control of a native session. Fail open even when Pai isn't available.
ignore_bridge_failure :: proc "c" (_: p.Signal) {p._exit(0)}
ingest :: proc(a: []string) {
	if len(a) < 2 || len(a) > 3 || env("PAI_SESSION") != "" || env("PAI_HOOK") != "" {return}
	name, kind := a[0], a[1]
	if native_event(name, kind) == "" || name == "claude" && env("GROK_SESSION_ID") != "" {return}
	passive = true
	p.signal(.SIGALRM, ignore_bridge_failure)
	p.alarm(3)
	// A Stop envelope can contain a whole answer. Grow on demand up to
	// the harness frame limit, then decode only the routing metadata.
	buf: [dynamic]byte
	block: [16384]byte
	for {
		k := p.read(0, &block[0], len(block))
		if k < 0 && p.errno() == .EINTR {continue}
		if k < 0 || len(buf) + int(k) > MAX_FRAME {return}
		if k == 0 {break}
		append(&buf, ..block[:int(k)])
	}
	input: struct {
		cwd, session_id, hook_event_name:         string,
		conversationId, sessionId, hookEventName: string,
	}
	if json.unmarshal_string(string(buf[:]), &input, .JSON) != nil {return}
	id, event_name := input.session_id, input.hook_event_name
	switch name {
	case "agy":
		id = input.conversationId; event_name = input.hookEventName
	case "grok":
		id = input.sessionId; event_name = input.hookEventName
	case "copilot":
		id = input.sessionId; event_name = kind
	}
	cwd := os.getwd(context.allocator) or_else ""
	reported := input.cwd
	if event_name != kind ||
	   cwd == "" ||
	   len(id) < 1 ||
	   len(id) > 512 ||
	   !strings.has_prefix(reported, "/") ||
	   strings.contains(reported, "\x00") {return}
	here, there: p.stat_t
	if p.stat(".", &here) != .OK ||
	   p.stat(cs(reported), &there) != .OK ||
	   here.st_dev != there.st_dev ||
	   here.st_ino != there.st_ino {return}
	// The raw ID and the rest of the input never cross IPC.
	token := fingerprint(encode([]string{cwd, name, id}))[:32]
	call_daemon(
		Request{cmd = "presence", limit = 1, cwd = cwd, name = name, filter = kind, key = token},
	)
}

record_presence :: proc(c: ^Client, r: Request) {
	topic := native_event(r.name, r.filter)
	if r.sender != "" ||
	   topic == "" ||
	   len(r.key) != 32 ||
	   !valid_name(r.key) {fail(c, "invalid presence", 2); return}
	id := cat("ext-", r.key)
	query("begin")
	query(
		`insert into presence(id,cwd,harness,last_event,seen) values(?,?,?,?,unixepoch())
        on conflict(id) do update set seen=excluded.seen,last_event=excluded.last_event
        where presence.cwd=excluded.cwd and presence.harness=excluded.harness`,
		id,
		r.cwd,
		r.name,
		topic,
	)
	if one("select changes() n")["n"] == "1" {event(id, "", topic, r.name)}
	query("commit")
	reply(c, Obj{"status" = "observed"})
}

list_external :: proc(c: ^Client, r: Request) {
	items := make(Arr)
	rows := query(
		"select id,harness,last_event,seen from presence where cwd=? order by seen desc,id limit 101",
		r.cwd,
	)
	for row in rows[:min(len(rows), 100)] {append(&items, public_row(row))}
	reply(c, Obj{"external" = items, "truncated" = len(rows) > 100})
}
