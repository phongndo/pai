#+feature dynamic-literals
package pai

import "core:strings"

initialize :: proc(x: ^Agent, res: Obj, deadline: int) {
	x.protocol = int(res["protocolVersion"].(i64) or_else 0)
	cwd := one("select cwd from sessions where id=?", x.sid)["cwd"]
	params := Obj {
		"cwd" = cwd,
	}
	method := "session/new"
	can_load := false
	switch x.protocol {
	case 1:
		params["mcpServers"] = make(Arr)
		can_load = obj(res["agentCapabilities"])["loadSession"].(bool) or_else false
	case 2:
		_, can_load = obj(res["capabilities"])["session"].(Obj)
		if !can_load {disconnect(x, "agent does not advertise ACP sessions", .acp_unsupported); return}
	case:
		disconnect(x, "unsupported ACP protocol version", .protocol_unsupported)
		return
	}
	if x.native != "" {
		if !can_load {disconnect(x, "agent did not advertise loadSession", .resume_unsupported); return}
		params["sessionId"] = x.native
		method = "session/resume" if x.protocol == 2 else "session/load"
	}
	x.state = Opening {
		deadline = deadline,
		can_load = can_load,
	}
	request(x, method, params)
}

// A session ID can arrive after its first updates. Hold only bounded
// setup metadata, never a replayed transcript. Match identities at setup.
hold_update :: proc(x: ^Agent, params: Obj, kind: string) {
	if kind != "available_commands_update" &&
	   kind != "config_option_update" &&
	   kind != "usage_update" &&
	   !(x.protocol == 2 && kind == "state_update") {return}
	state := &x.state.(Opening)
	// V2 setup replaces both lists, including on omission. Only activity
	// can survive the response. Subsequent command updates remain live.
	if x.protocol == 2 &&
	   (kind == "config_option_update" ||
			   (state.stage == .Setup && kind == "available_commands_update")) {return}
	payload := params
	if kind == "usage_update" {
		// V1 session/load may replay a whole history of past samples.
		if x.protocol == 1 && state.stage == .Setup && x.native != "" {return}
		sample := acp_sample(obj(params["update"]), x.protocol)
		if len(sample) == 0 {return}
		payload = Obj {
			"sessionId" = str(params["sessionId"]),
			"update" = Obj{"sessionUpdate" = kind, "sample" = sample},
		}
	}
	frame := encode(payload)
	if state.buffered + len(frame) > 262144 || len(state.updates) >= 64 {
		disconnect(x, "too much ACP setup metadata", .resource_limit)
		return
	}
	state.buffered += len(frame)
	state.updates.allocator = heap
	append(&state.updates, keep(frame))
}

free_opening :: proc(s: Opening) {
	for frame in s.updates {delete(frame, heap)}
	delete(s.updates)
	delete(s.snapshot, heap)
}

command_snapshot :: proc(x: ^Agent, raw: Val) -> string {
	items, ok := raw.(Arr)
	if !ok {return ""}
	commands := make(Arr)
	for v in items {
		o := obj(v)
		if !valid_selection(str(o["name"])) {continue}
		if x.protocol == 2 && str(o["type"]) != "command" {continue}
		append(&commands, v)
	}
	if len(commands) == 0 {return "[]"}
	s := encode(commands)
	return s if len(s) <= 65536 else ""
}

opened :: proc(x: ^Agent, response: Obj) {
	s := &x.state.(Opening)
	res := response
	resuming := x.native != "" && s.stage == .Setup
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
	activity := ""
	commands := res["availableCommands"]
	if x.protocol == 2 && s.stage == .Setup && commands == nil {commands = make(Arr)}
	config := res["configOptions"]
	for frame in s.updates {
		params := obj(decode(strings.clone(frame)))
		if str(params["sessionId"]) != x.native {continue}
		u := obj(params["update"])
		switch str(u["sessionUpdate"]) {
		case "available_commands_update":
			commands = u["availableCommands"]
		case "config_option_update":
			config = u["configOptions"]
		case "usage_update":
			record_sample(x, obj(u["sample"]))
		case "state_update":
			activity = str(u["state"])
		}
	}
	if x.protocol == 2 && (resuming || activity != "") && activity != "idle" {
		disconnect(x, "cannot attach without a confirmed idle ACP session", .session_busy)
		return
	}
	if commands != nil {
		query("update sessions set commands=? where id=?", command_snapshot(x, commands), x.sid)
	}
	if s.snapshot != "" {
		previous := obj(decode(s.snapshot))
		if !("models" in res) {
			models := obj(previous["models"])
			models["currentModelId"] =
				one("select requested_model from settings where id=?", x.sid)["requested_model"]
			res["models"] = models
		}
		if config == nil && s.stage == .Model {config = previous["configOptions"]}
	}
	if !("configOptions" in res) && config != nil {res["configOptions"] = config}
	// Consume metadata once. The next configuration RPC has its own updates.
	for frame in s.updates {delete(frame, heap)}
	clear(&s.updates)
	s.buffered = 0
	options := selectors(res, x.protocol)
	if !configure_session(x, s^, options, res) {return}
	query("begin")
	save_settings(x.sid, options)
	query(
		"update sessions set native=?,can_load=?,protocol=?,status='idle',error='' where id=?",
		x.native,
		"1" if s.can_load else "0",
		dec(x.protocol),
		x.sid,
	)
	event(x.sid, "", "ready")
	if x.resuming {event(x.sid, "", "resumed")}
	free_opening(s^)
	x.state = Idle{}
	commit_mailbox(x)
}
