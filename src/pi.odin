#+feature dynamic-literals
package pai

import "core:strings"

// Pi can settle before replying to prompt. agent_end alone can be
// followed by automatic retries, follow-ups or compaction.
Pi_Work :: struct {
	accepted, settled: bool,
	compact:           bool,
	deadline:          int,
	last:              enum {
		Missing,
		Stopped,
		Failed,
		Aborted,
		Partial,
	},
}

pi_request :: proc(x: ^Agent, kind: string, text := "") {
	x.rpc += 1
	frame := Obj {
		"id"   = dec(x.rpc),
		"type" = kind,
	}
	if text != "" {frame["message"] = text}
	write_line(&x.io, encode(frame))
}

pi_model :: proc(m: Obj) -> string {
	provider, id := str(m["provider"]), str(m["id"])
	if !valid_selection(provider) || provider == "unknown" || !valid_selection(id) {return ""}
	return cat(provider, "/", id)
}

pi_open :: proc(x: ^Agent, cmd: string, data: Obj) {
	if _, init := x.state.(Initializing); init {
		if cmd != "get_state" {disconnect(x, "missing Pi state"); return}
		id := str(data["sessionId"])
		if strings.contains_any(id, "/\\") ||
		   strings.has_prefix(id, "-") {disconnect(x, "invalid Pi session ID"); return}
		if !native_id(x, id) {return}
		if (data["isStreaming"].(bool) or_else true) ||
		   (data["isCompacting"].(bool) or_else true) ||
		   (data["pendingMessageCount"].(i64) or_else -1) != 0 {
			disconnect(x, "Pi is not idle", .session_busy); return
		}
		model := pi_model(obj(data["model"]))
		meta := Obj {
			"model"  = model,
			"effort" = data["thinkingLevel"],
			"resume" = str(data["sessionFile"]) != "",
		}
		if native_stage(x, meta) {pi_request(x, "get_commands")}
		return
	}
	s := x.state.(Opening)
	meta := obj(decode(strings.clone(s.snapshot)))
	if s.stage == .Setup {
		if cmd != "get_commands" {disconnect(x, "missing Pi commands"); return}
		meta["commands"] = native_commands(data["commands"])
		if native_stage(x, meta, .Model) {pi_request(x, "get_available_models")}
		return
	}
	if cmd != "get_available_models" {disconnect(x, "missing Pi model list"); return}
	models := make(Arr)
	for entry in arr(data["models"]) {
		if name := pi_model(obj(entry)); name != "" {append(&models, name)}
	}
	native_ready(x, meta, models, make(Arr), meta["resume"].(bool) or_else false)
}

pi_settle :: proc(x: ^Agent, state: Pi_Work) {
	if !state.accepted || !state.settled {return}
	pi_stats(x)
	switch state.last {
	case .Stopped:
		complete(x, {.done, "end_turn", ""})
	case .Aborted:
		complete(x, {.cancelled, "cancelled", ""})
	case .Failed:
		native_failure(x, "Pi reported an assistant error")
	case .Partial, .Missing:
		complete(x, {.incomplete, "Pi settled without a final answer", ""})
	}
}

pi_progress :: proc(x: ^Agent, w: ^Running, m: Obj, batch: ^bool) -> bool {
	kind := str(m["type"])
	if kind != "tool_execution_start" && kind != "tool_execution_end" {return false}
	if w.progress.(Pi_Work).compact {return true}
	native_tool(
		x,
		batch,
		str(m["toolCallId"]),
		str(m["toolName"]),
		kind == "tool_execution_end",
		m["isError"].(bool) or_else false,
	)
	return true
}

pi_receive :: proc(x: ^Agent, m: Obj) {
	kind := str(m["type"])
	if kind == "" {disconnect(x, "invalid Pi frame"); return}
	w := active(x)
	if kind == "extension_ui_request" {
		switch str(m["method"]) {
		case "select":
			ask(x, m["id"], m)
		case "confirm", "input", "editor":
			// Arbitrary extension dialogs have no one-time permission semantics.
			write_line(
				&x.io,
				encode(Obj{"type" = "extension_ui_response", "id" = m["id"], "cancelled" = true}),
			)
			if w != nil {event(x.sid, dec(w.turn), "unsupported_request", "Pi extension dialog")}
		}
		return
	}
	if kind == "response" {
		cmd := str(m["command"])
		id := str(m["id"])
		if cmd == "get_session_stats" && strings.has_prefix(id, "stats-") {
			if x.stats_turn > 0 && id == cat("stats-", dec(x.stats_turn)) {
				stats := obj(obj(m["data"])["contextUsage"])
				if m["success"].(bool) or_else false {context_report(x, x.stats_turn, stats["tokens"], stats["contextWindow"])}
				x.stats_turn = 0
			}
			return
		}
		if cmd == "abort" && strings.has_prefix(id, "abort-") {return}
		if id != dec(x.rpc) {disconnect(x, "unexpected Pi response"); return}
		if _, idle := x.state.(Idle); idle {disconnect(x, "duplicate Pi reply"); return}
		success, valid := m["success"].(bool)
		if !valid {disconnect(x, "missing Pi response status"); return}
		if w != nil && w.progress.(Pi_Work).compact {
			if cmd != "compact" {disconnect(x, "invalid compact response"); return}
			if !success {native_failure(x, str(m["error"])); return}
			event(x.sid, dec(w.turn), "context", "compacted")
			pi_stats(x)
			complete(x, {.done, "compacted", ""})
			return
		}
		if w != nil &&
		   (cmd != "prompt" ||
				   w.progress.(Pi_Work).accepted) {disconnect(x, "unexpected Pi prompt response"); return}
		if !success {
			native_failure(x, str(m["error"]))
			return
		}
		data := obj(m["data"])
		if w == nil {pi_open(x, cmd, data); return}
		state := &w.progress.(Pi_Work)

		switch str(data["disposition"]) {
		case "handled":
			complete(x, {.incomplete, "Pi extension handled the prompt", ""})
		case "started":
			state.accepted = true
			state.deadline = 0
			pi_settle(x, state^)
		case:
			disconnect(x, "unknown or queued Pi prompt disposition")
		}
		return
	}
	if w == nil {
		if kind == "agent_start" {disconnect(x, "unowned Pi run", .session_busy)}
		return
	}
	if w.progress.(Pi_Work).compact {return}
	state := &w.progress.(Pi_Work)
	switch kind {
	case "message_end":
		msg := obj(m["message"])
		if str(msg["role"]) != "assistant" {return}
		usage := obj(msg["usage"])
		native_usage(x, usage["input"], usage["output"], "message")
		clear(&w.answer); w.final_start = 0
		switch str(msg["stopReason"]) {
		case "stop":
			state.last = .Stopped
		case "length":
			state.last = .Partial
		case "aborted":
			state.last = .Aborted; return
		case "error":
			state.last = .Failed; return
		case:
			state.last = .Missing; return
		}
		pieces: [dynamic]string
		for block in arr(msg["content"]) {
			if b := obj(block); str(b["type"]) == "text" {append(&pieces, str(b["text"]))}
		}
		native_answer(x, strings.join(pieces[:], ""))
	case "agent_settled":
		if m["aborted"].(bool) or_else false {state.last = .Aborted}
		state.settled = true
		pi_settle(x, state^)
	}
}

pi_stats :: proc(x: ^Agent) {
	x.stats_turn = active(x).turn
	write_line(
		&x.io,
		encode(Obj{"type" = "get_session_stats", "id" = cat("stats-", dec(x.stats_turn))}),
	)
}
