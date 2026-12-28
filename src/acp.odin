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
			`select turn,prompt,commands from turns join sessions using(id)
			where id=? and turns.status='queued' order by turn limit 1`,
			x.sid,
		)
		if t == nil {query("commit"); return}
		// During a reload, an absent command list differs from an empty one.
		if t["commands"] == "" && command_name(t["prompt"]) != "" {
			x.state = Awaiting_Commands{ms() + 3000}
			query("commit")
			return
		}
		if !advertised(t["prompt"], t["commands"]) {
			query(
				"update turns set status='failed',reason='command no longer available' where turn=?",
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

permission_result :: proc(x: ^Agent, id: Val, option: string) {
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
	for r in query("select rpc from pending where id=?", x.sid) {
		permission_result(x, decode(r["rpc"]), "")
	}
	query("delete from pending where id=?", x.sid)
	event(x.sid, dec(work.turn), "cancelling")
	query("commit")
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
	work, running := x.state.(Running)
	if !running || str(params["sessionId"]) != x.native {
		permission_result(x, id, "")
		return
	}
	if one("select ticket from pending where id=? and rpc=?", x.sid, encode(id)) != nil {
		disconnect(x, "duplicate ACP permission id")
		return
	}
	body := encode(params)
	if len(body) > 65536 || len(arr(params["options"])) == 0 {
		event(x.sid, dec(work.turn), "permission_cancelled", "oversized or missing options")
		permission_result(x, id, "")
		return
	}
	query("begin")
	event(x.sid, dec(work.turn), "permission", clip(str(obj(params["toolCall"])["title"]), 256))
	query(
		"insert into pending values(last_insert_rowid(),?,?,?,?)",
		x.sid,
		dec(work.turn),
		encode(id),
		body,
	)
	query("commit")
}

select_option :: proc(c: ^Client, x: ^Agent, r: Choice) {
	if x == nil {
		fail(c, "no live permission on an offline session")
		return
	}
	work, running := x.state.(Running)
	if !running {fail(c, "no live permission"); return}
	t := one("select * from pending where id=? and ticket=?", x.sid, r.ticket)
	if t == nil {fail(c, "stale permission ticket"); return}
	for op in arr(obj(decode(t["params"]))["options"]) {
		o := obj(op)
		if str(o["optionId"]) != r.option || r.option == "" {continue}
		kind := str(o["kind"])
		if kind != "allow_once" && kind != "reject_once" {break}
		query("begin")
		query("delete from pending where ticket=?", r.ticket)
		event(x.sid, dec(work.turn), "selected", cat(r.ticket, " ", r.option))
		query("commit")
		permission_result(x, decode(t["rpc"]), r.option)
		reply(c, Row{"status" = "selected", "ticket" = r.ticket})
		return
	}
	fail(c, "stale ticket or invalid option, only allow_once and reject_once are supported")
}

update :: proc(x: ^Agent, params: Obj) {
	if str(params["sessionId"]) != x.native || x.native == "" {return}
	u := obj(params["update"])
	kind := str(u["sessionUpdate"])
	if kind == "config_option_update" {
		if _, opening := x.state.(Opening); !opening {
			save_settings(x.sid, selectors(u))
		}
		return
	}
	if kind == "available_commands_update" {
		commands := encode(arr(u["availableCommands"]))
		if len(commands) > 65536 {commands = "[]"}
		query("begin")
		query("update sessions set commands=? where id=?", commands, x.sid)
		if awaiting_commands(x) {
			x.state = Idle{}
			commit_mailbox(x)
		} else {
			query("commit")
		}
		return
	}
	// ACP load replays the transcript before responding. Only live output belongs
	// to a turn. Never persist thought chunks, raw tool arguments or diffs.
	work := active(x)
	if work == nil {return}
	switch kind {
	case "agent_message_chunk":
		content := obj(u["content"])
		if str(content["type"]) == "text" {
			text := str(content["text"])
			if len(work.answer) + len(text) > 1024 * 1024 {
				disconnect(x, "answer exceeds 1 MiB")
				return
			}
			append(&work.answer, ..transmute([]byte)text)
		}
	}
}

// Batch only adjacent progress notifications from this one socket read.
// A response, permission, cancellation or bad frame always ends the batch.
tool_progress :: proc(x: ^Agent, m: Obj, batch: ^bool) -> bool {
	if str(m["method"]) != "session/update" ||
	   "id" in m ||
	   str(m["jsonrpc"]) != "2.0" {return false}
	params := obj(m["params"])
	u := obj(params["update"])
	kind := str(u["sessionUpdate"])
	if kind != "tool_call" && kind != "tool_call_update" {return false}
	if work := active(x); work != nil && str(params["sessionId"]) == x.native {
		if !batch^ {query("begin"); batch^ = true}
		event(
			x.sid,
			dec(work.turn),
			kind,
			clip(
				strings.join(
					[]string{str(u["toolCallId"]), str(u["status"]), str(u["title"])},
					" ",
				),
				512,
			),
		)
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
	why := ""
	if err != nil {
		why = cat("ACP error ", encode(err["code"]), " ", clip(str(err["message"]), 512))
		if active(x) == nil {
			disconnect(x, why)
			return
		}
	} else if _, valid_result := m["result"].(Obj); !valid_result || "error" in m {
		disconnect(x, "invalid ACP response")
		return
	}
	switch state in x.state {
	case Initializing:
		if (res["protocolVersion"].(i64) or_else 0) != 1 {
			disconnect(x, "requires ACP protocolVersion 1")
			return
		}
		load := obj(res["agentCapabilities"])["loadSession"].(bool) or_else false
		cwd := one("select cwd from sessions where id=?", x.sid)["cwd"]
		params := Obj {
			"cwd"        = cwd,
			"mcpServers" = make(Arr),
		}
		method := "session/new"
		if x.native != "" {
			if !load {
				disconnect(x, "agent did not advertise loadSession")
				return
			}
			params["sessionId"] = x.native
			method = "session/load"
		}
		x.state = Opening {
			deadline = state.deadline,
			can_load = load,
		}
		request(x, method, params)
	case Opening:
		if x.native != "" && "sessionId" in res && str(res["sessionId"]) != x.native {
			disconnect(x, "agent returned a different native session")
			return
		}
		if x.native == "" {
			native := str(res["sessionId"])
			if native == "" || len(native) > 4096 || strings.contains(native, "\x00") {
				disconnect(x, "missing or invalid ACP sessionId")
				return
			}
			x.native = keep(native)
		}
		options := selectors(res)
		if !configure_session(x, state, options) {return}
		query("begin")
		save_settings(x.sid, options)
		query(
			"update sessions set native=?,can_load=?,status='idle',error='' where id=?",
			x.native,
			"1" if state.can_load else "0",
			x.sid,
		)
		event(x.sid, "", "ready")
		x.state = Idle{}
		commit_mailbox(x)
	case Running, Cancelling:
		status := Outcome.failed
		if err == nil {
			why = str(res["stopReason"])
			switch why {
			case "cancelled":
				status = .cancelled
			case "end_turn":
				status = .done
			case "":
				disconnect(x, "missing ACP stopReason")
				return
			case:
				status = .incomplete
			}
		}
		query("begin")
		finish(x, active(x), status, why)
		commit_mailbox(x)
	case Idle, Awaiting_Commands, nil:
		unreachable()
	}
}
