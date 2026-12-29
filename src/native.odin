#+feature dynamic-literals
package pai


Driver :: enum {
	acp,
	codex,
	claude,
	pi,
}

driver_kind :: proc(name: string) -> (Driver, bool) {
	switch name {
	case "codex":
		return .codex, true
	case "claude":
		return .claude, true
	case "pi":
		return .pi, true
	case "acp":
		return .acp, true
	}
	return .acp, false
}

preferences :: proc(sid: string) -> Row {
	return one("select requested_model,requested_effort from settings where id=?", sid)
}

// Only the first launch creates an identity. A resume uses the recorded
// native ID, never "most recent", even if the installed presets changed.
native_args :: proc(d: Driver, s: Row, argv: ^[dynamic]cstring) -> string {
	if d != .claude && d != .pi {return ""}
	pref := preferences(s["id"])
	if m := pref["requested_model"]; m != "" {append(argv, "--model", cs(m))}
	if e := pref["requested_effort"];
	   e != "" {append(argv, "--effort" if d == .claude else "--thinking", cs(e))}
	if saved := s["native"]; saved != "" {
		append(argv, "--resume" if d == .claude else "--session", cs(saved))
	} else if d == .claude {
		id :=
			one(`select lower(hex(randomblob(4))||'-'||hex(randomblob(2))||'-4'||substr(hex(randomblob(2)),2)||'-8'||substr(hex(randomblob(2)),2)||'-'||hex(randomblob(6))) id`)["id"]
		append(argv, "--session-id", cs(id))
		return id
	}
	return ""
}

native_start :: proc(x: ^Agent, provisional: string) {
	switch x.driver {
	case .codex:
		request(
			x,
			"initialize",
			Obj{"clientInfo" = Obj{"name" = "pai", "title" = "Pai", "version" = VERSION}},
		)
	case .claude:
		if provisional != "" {x.native = keep(provisional)}
		claude_control(x, "initialize")
	case .pi:
		pi_request(x, "get_state")
	case .acp:
		unreachable()
	}
}

native_receive :: proc(x: ^Agent, m: Obj) {
	if m == nil {disconnect(x, "invalid native frame"); return}
	switch x.driver {
	case .codex:
		codex_receive(x, m)
	case .claude:
		claude_receive(x, m)
	case .pi:
		pi_receive(x, m)
	case .acp:
		unreachable()
	}
}

// Retain just the projection required by the next setup reply. Never
// retain a transcript, account metadata, or the native configuration.
native_stage :: proc(x: ^Agent, snapshot: Obj, stage: Opening_Stage = .Setup) -> bool {
	data := encode(snapshot)
	if len(data) >
	   262144 {disconnect(x, "native setup exceeds 256 KiB", .resource_limit); return false}
	until := deadline(x)
	if old, ok := x.state.(Opening); ok {free_opening(old)}
	x.state = Opening {
		deadline = until,
		snapshot = keep(data),
		stage    = stage,
	}
	return true
}

native_id :: proc(x: ^Agent, id: string) -> bool {
	if !valid_selection(id) || (x.native != "" && id != x.native) {
		disconnect(x, "missing or changed native session identity", .native_session_missing)
		return false
	}
	if x.native == "" {x.native = keep(id)}
	return true
}

native_commands :: proc(items: Val) -> Arr {
	commands := make(Arr)
	for v in arr(items) {
		o := obj(v)
		if name := str(o["name"]); valid_selection(name) {
			append(&commands, Obj{"name" = name, "description" = clip(str(o["description"]), 256)})
		}
	}
	return commands
}

native_ready :: proc(x: ^Agent, meta: Obj, models, levels: Arr, resume := true) {
	options: [dynamic]Selector
	pref := preferences(x.sid)
	keys := [2]string{"model", "effort"}
	for key, i in keys {
		current := str(meta[key])
		values := models if i == 0 else levels
		s := Selector {
			id       = key,
			category = "model" if i == 0 else "thought_level",
			current  = current,
			method   = "new",
		}
		for v in values {
			if valid_selection(str(v)) {append(&s.values, str(v))}
		}
		want := pref[cat("requested_", key)]
		if want != "" && want != current {
			disconnect(
				x,
				cat("native harness did not confirm ", key, " ", want),
				.config_unconfirmed,
			)
			return
		}
		if valid_selection(current) || len(s.values) > 0 {append(&options, s)}
	}
	commands := command_snapshot(x, meta["commands"])
	if commands == "" {commands = "[]"}
	query("begin")
	save_settings(x.sid, options)
	query(
		"update sessions set native=?,can_load=?,commands=?,status='idle',error='' where id=?",
		x.native,
		"1" if resume else "0",
		commands,
		x.sid,
	)
	event(x.sid, "", "ready")
	if x.resuming {event(x.sid, "", "resumed")}
	free_opening(x.state.(Opening))
	x.state = Idle{}
	commit_mailbox(x)
}

native_prompt :: proc(x: ^Agent, text: string, compact: bool) {
	w := active(x)
	switch x.driver {
	case .codex:
		w.progress = Codex_Work {
			compact  = compact,
			deadline = ms() + 60000,
		}
		if compact {request(x, "thread/compact/start", Obj{"threadId" = x.native}); return}
		request(
			x,
			"turn/start",
			Obj {
				"threadId" = x.native,
				"input" = Arr{Obj{"type" = "text", "text" = text, "text_elements" = Arr{}}},
			},
		)
	case .claude:
		w.progress = Claude_Work{}
		write_line(
			&x.io,
			encode(
				Obj {
					"type" = "user",
					"session_id" = x.native,
					"parent_tool_use_id" = nil,
					"message" = Obj{"role" = "user", "content" = text},
				},
			),
		)
	case .pi:
		w.progress = Pi_Work {
			compact  = compact,
			deadline = ms() + 60000,
		}
		if compact {pi_request(x, "compact"); return}
		pi_request(x, "prompt", text)
	case .acp:
		unreachable()
	}
}

native_cancel :: proc(x: ^Agent) {
	switch x.driver {
	case .codex:
		// Interrupt needs the server's turn ID. A stop racing turn/start
		// stays pending until that response or the cancellation deadline.
		if id := active(x).progress.(Codex_Work).id; id != "" {
			write_line(
				&x.io,
				encode(
					Obj {
						"id" = i64(-x.rpc),
						"method" = "turn/interrupt",
						"params" = Obj{"threadId" = x.native, "turnId" = id},
					},
				),
			)
		}
	case .claude:
		claude_control(x, "interrupt")
	case .pi:
		write_line(&x.io, encode(Obj{"id" = cat("abort-", dec(x.rpc)), "type" = "abort"}))
	case .acp:
		unreachable()
	}
}

// Normalize only individual tool decisions. The original request is kept
// in the temporary ticket for operator inspection, never in event history.
native_permission :: proc(x: ^Agent, id: Val, title: string, raw: Obj) {
	if !valid_selection(
		str(id),
	) {if _, ok := id.(i64); !ok {disconnect(x, "invalid approval ID"); return}}
	record_permission(
		x,
		id,
		Obj {
			"sessionId" = x.native,
			"title" = title,
			"native" = raw,
			"options" = Arr {
				Obj{"optionId" = "allow", "kind" = "allow_once", "name" = "Allow once"},
				Obj{"optionId" = "deny", "kind" = "reject_once", "name" = "Deny once"},
			},
		},
	)
}

native_choice :: proc(x: ^Agent, id: Val, option: string, params: Obj) {
	allow := option == "allow"
	switch x.driver {
	case .codex:
		write_line(
			&x.io,
			encode(Obj{"id" = id, "result" = Obj{"decision" = "accept" if allow else "decline"}}),
		)
	case .claude:
		reply := Obj {
			"behavior" = "deny",
			"message"  = "Operator did not approve this tool call",
		}
		if allow {reply = Obj {
				"behavior"     = "allow",
				"updatedInput" = obj(params["native"])["input"],
			}}
		claude_reply(x, id, reply)
	case .pi, .acp:
		unreachable()
	}
}

native_answer :: proc(x: ^Agent, text: string) -> bool {
	w := active(x)
	if len(text) >
	   1024 * 1024 {disconnect(x, "answer exceeds 1 MiB", .resource_limit); return false}
	clear(&w.answer)
	w.final_start = 1
	append_answer(w, transmute([]byte)text)
	return true
}

native_tool :: proc(x: ^Agent, batch: ^bool, id, name: string, ended: bool, failed := false) {
	if !valid_selection(id) {return}
	// All three fields are present on native events. Only ACP patches
	// need to distinguish absent fields from explicit nulls.
	Tool :: struct {
		toolCallId, title, status: string,
	}
	begin_progress(batch)
	status := "in_progress"
	if ended {status = "failed" if failed else "completed"}
	event(
		x.sid,
		dec(active(x).turn),
		"tool_call_update" if ended else "tool_call",
		"",
		encode(Tool{clip(id, 256), clip(name, 256), status}),
	)
}

native_usage :: proc(x: ^Agent, input, output: Val, scope: string, cached: Val = nil) {
	i, ok := input.(i64)
	o, valid := output.(i64)
	if !ok || !valid || i < 0 || o < 0 {return}
	sample := Obj {
		"input_tokens"  = i,
		"output_tokens" = o,
		"scope"         = scope,
	}
	if n, known := cached.(i64); known && n >= 0 {sample["cache_read_tokens"] = n}
	event(x.sid, dec(active(x).turn), "usage", "", encode(sample))
}

native_failure :: proc(x: ^Agent, msg: string, fault := Fault.native_error) {
	why := clip(msg, 512)
	if why == "" {why = "native request failed"}
	if active(x) == nil {disconnect(x, why, fault); return}
	complete(x, Completion{.failed, why, encode(problem(fault, why))})
}
