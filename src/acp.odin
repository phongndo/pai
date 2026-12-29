#+feature dynamic-literals
package pai

import "core:strings"

request :: proc(x: ^Agent, method: string, params: Obj) {
	x.rpc += 1
	write_line(
		&x.io,
		encode(Obj{"jsonrpc" = "2.0", "id" = i64(x.rpc), "method" = method, "params" = params}),
	)
}

command_name :: proc(text: string) -> string {
	if !strings.has_prefix(text, "/") {return ""}
	name := text[1:]
	if end := strings.index_any(name, " \t\n\r"); end >= 0 {name = name[:end]}
	// An absolute path with more than one component is ordinary prose.
	if strings.contains(name, "/") {return ""}
	return name
}

awaiting_commands :: proc(x: ^Agent) -> bool {
	_, waiting := x.state.(Awaiting_Commands)
	return waiting
}

advertised :: proc(text, commands: string) -> bool {
	name := command_name(text)
	if name == "" {return true}
	for v in arr(decode(commands)) {
		if str(obj(v)["name"]) == name {return true}
	}
	return false
}

// Called in the transaction which made work eligible (submit, open or
// complete). Claim the FIFO head in the same commit, before any ACP write.
commit_mailbox :: proc(x: ^Agent) {
	if _, idle := x.state.(Idle); !idle {query("commit"); return}
	for {
		t := one(
			`select turn,prompt,commands,kind from turns join sessions using(id)
			where id=? and turns.status='queued' order by turn limit 1`,
			x.sid,
		)
		if t == nil {
			if limits.idle_seconds > 0 &&
			   one(
				   `select id from sessions where id=?1 and can_load=1
				   and (select status from turns where id=?1 order by turn desc limit 1)='done'`,
				   x.sid,
			   ) !=
				   nil {
				x.state = Idle{ms() + limits.idle_seconds * 1000}
			}
			query("commit"); return
		}
		// During a reload, an absent command list differs from an empty one.
		if t["commands"] == "" && command_name(t["prompt"]) != "" {
			x.state = Awaiting_Commands{ms() + 3000}
			query("commit")
			return
		}
		if !advertised(t["prompt"], t["commands"]) {
			query(
				"update turns set status='failed',reason='command no longer available',failure=? where turn=?",
				encode(problem(.command_unsupported, "command no longer available")),
				t["turn"],
			)
			event(x.sid, t["turn"], "failed", "command no longer available")
			continue
		}
		query("update turns set status='running' where turn=?", t["turn"])
		event(x.sid, t["turn"], "running")
		query("commit")
		x.state = Running {
			turn   = num(t["turn"]),
			answer = make([dynamic]byte, 0, 0, heap),
		}
		if x.driver != .acp {native_prompt(x, t["prompt"], t["kind"] == "compact"); return}
		if x.protocol == 2 {active(x).progress = new(Foreground, heap)}
		request(
			x,
			"session/prompt",
			Obj {
				"sessionId" = x.native,
				"prompt" = Arr{Obj{"type" = "text", "text" = t["prompt"]}},
			},
		)
		return
	}
}

permission_result :: proc(x: ^Agent, id: Val, option: string, params: Obj = nil) {
	if x.driver != .acp {native_choice(x, id, option, params); return}
	outcome := Obj {
		"outcome" = "cancelled",
	}
	if option != "" {
		outcome = Obj {
			"outcome"  = "selected",
			"optionId" = option,
		}
	}
	write_line(
		&x.io,
		encode(Obj{"jsonrpc" = "2.0", "id" = id, "result" = Obj{"outcome" = outcome}}),
	)
}

cancel :: proc(x: ^Agent, work: Running) {
	x.state = Cancelling{work, ms() + 5000}
	query("begin")
	query("update turns set status='cancelling' where turn=?", dec(work.turn))
	for r in query("select rpc,kind from pending where id=?", x.sid) {
		if r["kind"] ==
		   "question" {question_reply(x, decode(r["rpc"]), nil, nil)} else {permission_result(x, decode(r["rpc"]), "")}
	}
	query("delete from pending where id=?", x.sid)
	event(x.sid, dec(work.turn), "cancelling")
	query("commit")
	if x.driver != .acp {native_cancel(x); return}
	write_line(
		&x.io,
		encode(
			Obj {
				"jsonrpc" = "2.0",
				"method" = "session/cancel",
				"params" = Obj{"sessionId" = x.native},
			},
		),
	)
}

inbound :: proc(x: ^Agent, method: string, id: Val, params: Obj) {
	if method != "session/request_permission" {
		write_line(
			&x.io,
			encode(
				Obj {
					"jsonrpc" = "2.0",
					"id" = id,
					"error" = Obj{"code" = i64(-32601), "message" = "unsupported client method"},
				},
			),
		)
		return
	}
	record_permission(x, id, params)
}

record_permission :: proc(x: ^Agent, id: Val, params: Obj) {
	work, running := x.state.(Running)
	if !running || str(params["sessionId"]) != x.native {
		permission_result(x, id, "")
		return
	}
	if one("select ticket from pending where id=? and rpc=?", x.sid, encode(id)) != nil {
		disconnect(x, "duplicate permission id")
		return
	}
	body := encode(params)
	if len(body) > 65536 || len(arr(params["options"])) == 0 {
		event(x.sid, dec(work.turn), "permission_cancelled", "oversized or missing options")
		permission_result(x, id, "")
		return
	}
	info := permission_info(params)
	if info == nil {
		event(x.sid, dec(work.turn), "permission_cancelled", "invalid or duplicate option id")
		permission_result(x, id, "")
		return
	}
	query("begin")
	event(
		x.sid,
		dec(work.turn),
		"permission",
		str(info["title"]),
		encode(Obj{"title" = info["title"]}),
	)
	query(
		"insert into pending values(last_insert_rowid(),?,?,?,?,'permission')",
		x.sid,
		dec(work.turn),
		encode(id),
		body,
	)
	query("commit")
}

// The RPC identifier belongs to the agent's request namespace. Preserve
// the JSON type, and never answer a withdrawn or completed ticket twice.
withdraw_permission :: proc(x: ^Agent, rpc: Val) {
	if rpc == nil {return}
	p := one("select ticket,turn,kind from pending where id=? and rpc=?", x.sid, encode(rpc))
	if p == nil {return}
	query("begin")
	query("delete from pending where ticket=?", p["ticket"])
	event(
		x.sid,
		p["turn"],
		"question_cancelled" if p["kind"] == "question" else "permission_cancelled",
		"withdrawn",
		encode(Obj{"ticket" = p["ticket"]}),
	)
	query("commit")
	if x.driver == .acp {permission_result(x, rpc, "")}
}

select_option :: proc(c: ^Client, x: ^Agent, r: Choice) {
	if x == nil {
		fail(c, "no live permission on an offline session", 1, .stale_permission)
		return
	}
	work, running := x.state.(Running)
	if !running {fail(c, "no live permission", 1, .stale_permission); return}
	t := one("select * from pending where id=? and ticket=?", x.sid, r.ticket)
	if t == nil {fail(c, "stale permission ticket", 1, .stale_permission); return}
	if (t["kind"] == "question") !=
	   r.answer {fail(c, "wrong ticket type", 1, .invalid_option); return}
	if r.answer {answer(c, x, t, r.option); return}
	for op in arr(obj(decode(t["params"]))["options"]) {
		o := obj(op)
		if str(o["optionId"]) != r.option || r.option == "" {continue}
		kind := str(o["kind"])
		if kind != "allow_once" && kind != "reject_once" {break}
		query("begin")
		query("delete from pending where ticket=?", r.ticket)
		event(
			x.sid,
			dec(work.turn),
			"selected",
			cat(r.ticket, " ", r.option),
			encode(Obj{"ticket" = r.ticket, "option" = r.option}),
		)
		query("commit")
		permission_result(x, decode(t["rpc"]), r.option, obj(decode(t["params"])))
		reply(c, Obj{"status" = "selected", "ticket" = r.ticket})
		return
	}
	fail(
		c,
		"stale ticket or invalid option, only allow_once and reject_once are supported",
		1,
		.invalid_option,
	)
}

// Antigravity ACP turns HTTP 429 quota exhaustion into a standalone
// warning chunk followed by stopReason="end_turn". Match only the
// exact single-line banner shape so assistant prose mentioning quota
// can never trip it. Check the warning prefix first to reject normal
// chunks on byte 0.
acp_quota_banner :: proc(text: string) -> bool {
	t := strings.trim_space(text)
	if len(t) == 0 || len(t) > 256 {return false}
	if !strings.has_prefix(t, "⚠ ") && !strings.has_prefix(t, "⚠️ ") {return false}
	return(
		!strings.contains_rune(t, '\n') &&
		(strings.contains(t, "quota reached.") || strings.contains(t, "Quota reached.")) \
	)
}

clear_quota :: proc(work: ^Running) {
	if work == nil {return}
	work.quota_start = 0
	if f, ok := work.progress.(^Foreground); ok {f.quota_message = 0}
}

acp_quota_reason :: proc(work: ^Running) -> string {
	if work == nil {return ""}
	if f, ok := work.progress.(^Foreground); ok {
		if f.quota_message <= 0 || f.quota_message > len(f.messages) {return ""}
		return strings.clone(strings.trim_space(string(f.messages[f.quota_message - 1].text[:])))
	}
	if work.quota_start <= 0 || work.quota_start > len(work.answer) {return ""}
	return strings.clone(strings.trim_space(string(work.answer[work.quota_start - 1:])))
}

update :: proc(x: ^Agent, params: Obj) {
	u := obj(params["update"])
	kind := str(u["sessionUpdate"])
	if _, opening := x.state.(Opening); opening {hold_update(x, params, kind); return}
	if str(params["sessionId"]) != x.native || x.native == "" {return}
	if kind == "usage_update" {record_sample(x, acp_sample(u, x.protocol)); return}
	if kind == "config_option_update" {
		refresh_settings(x, u)
		return
	}
	if kind == "available_commands_update" {
		commands := command_snapshot(x, u["availableCommands"])
		query("begin")
		query("update sessions set commands=? where id=?", commands, x.sid)
		mark_dirty(x.sid)
		if awaiting_commands(x) {
			x.state = Idle{}
			commit_mailbox(x)
		} else {
			query("commit")
		}
		return
	}
	if x.protocol == 2 && kind == "state_update" {foreground_state(x, u); return}
	// ACP load replays the transcript before responding. Only live output belongs
	// to a turn. Never persist thought chunks, raw tool arguments or diffs.
	work := active(x)
	if work == nil {return}
	if _, v2 := work.progress.(^Foreground); v2 {
		switch kind {
		case "user_message", "user_message_chunk", "agent_message", "agent_message_chunk":
			foreground_message(x, u, kind)
			return
		}
	}
	switch kind {
	case "plan", "plan_update", "plan_removed":
		clear_quota(work)
		event(x.sid, dec(work.turn), kind, "", encode(plan_progress(u)))
	case "agent_message_chunk":
		content := obj(u["content"])
		if str(content["type"]) == "text" {
			text := str(content["text"])
			if len(work.answer) + len(text) > 1024 * 1024 {
				disconnect(x, "answer exceeds 1 MiB", .resource_limit)
				return
			}
			if len(strings.trim_space(text)) > 0 {
				at_line_start :=
					len(work.answer) == 0 ||
					work.answer[len(work.answer) - 1] == '\n' ||
					strings.has_prefix(text, "\n")
				work.quota_start =
					len(work.answer) + 1 if at_line_start && acp_quota_banner(text) else 0
			}
			append_answer(work, transmute([]byte)text)
		} else {
			work.quota_start = 0
		}
	}
}

// Batch only adjacent progress notifications from this one socket read.
// A response, permission, cancellation or bad frame always ends the batch.
acp_progress :: proc(x: ^Agent, work: ^Running, m: Obj, batch: ^bool) -> bool {
	if str(m["method"]) != "session/update" ||
	   "id" in m ||
	   str(m["jsonrpc"]) != "2.0" {return false}
	params := obj(m["params"])
	u := obj(params["update"])
	kind := str(u["sessionUpdate"])
	if kind != "tool_call" && kind != "tool_call_update" {return false}
	if work != nil && str(params["sessionId"]) == x.native {
		clear_quota(work)
		begin_progress(batch)
		event(x.sid, dec(work.turn), kind, "", encode(tool_patch(u)))
	}
	return true
}

receive :: proc(x: ^Agent, m: Obj) {
	if str(m["jsonrpc"]) != "2.0" {
		disconnect(x, "invalid ACP frame")
		return
	}
	if method := str(m["method"]); method != "" {
		params := obj(m["params"])
		if "id" in m {
			inbound(x, method, m["id"], params)
		} else if method == "$/cancel_request" {
			withdraw_permission(x, params["requestId"])
		} else if method == "session/update" {
			update(x, params)
		}
		return
	}
	if _, idle := x.state.(Idle); idle || awaiting_commands(x) {return}
	id, valid := m["id"].(i64)
	if !valid || id != i64(x.rpc) {
		disconnect(x, "unexpected ACP response id")
		return
	}
	if "error" in m && "result" in m {
		disconnect(x, "conflicting ACP response")
		return
	}
	res := obj(m["result"])
	err := obj(m["error"])
	if err != nil {
		if _, ok := err["code"].(i64); !ok {disconnect(x, "invalid ACP error code"); return}
		why := rpc_message(err)
		if active(x) == nil {
			disconnect(x, why, acp_fault(x, err), err["code"])
			return
		}
	} else if _, valid_result := m["result"].(Obj); !valid_result || "error" in m {
		disconnect(x, "invalid ACP response")
		return
	}
	switch state in x.state {
	case Initializing:
		initialize(x, res, state.deadline)
	case Opening:
		opened(x, res)
	case Running, Cancelling:
		prompt_reply(x, res, err)
	case Idle, Awaiting_Commands, nil:
		unreachable()
	}
}
