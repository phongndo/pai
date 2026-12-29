#+feature dynamic-literals
package pai

import "core:strings"

Claude_Work :: struct {
	interrupted: bool,
	fault:       Fault,
}

claude_control :: proc(x: ^Agent, subtype: string) {
	x.rpc += 1
	write_line(
		&x.io,
		encode(
			Obj {
				"type" = "control_request",
				"request_id" = dec(x.rpc),
				"request" = Obj{"subtype" = subtype},
			},
		),
	)
}

claude_reply :: proc(x: ^Agent, id: Val, result: Obj) {
	write_line(
		&x.io,
		encode(
			Obj {
				"type" = "control_response",
				"response" = Obj{"request_id" = id, "subtype" = "success", "response" = result},
			},
		),
	)
}

claude_control_response :: proc(x: ^Agent, r: Obj) {
	if str(r["request_id"]) != dec(x.rpc) {return}
	if w := active(x); w != nil {
		if _, ok := x.state.(Cancelling); ok && str(r["subtype"]) == "success" {
			state := &w.progress.(Claude_Work)
			state.interrupted = true
		}
		return
	}
	if _, idle := x.state.(Idle); idle {return}
	if str(r["subtype"]) != "success" {native_failure(x, str(r["error"])); return}
	data := obj(r["response"])
	if _, init := x.state.(Initializing); init {
		if str(data["session_state"]) !=
		   "idle" {disconnect(x, "Claude did not report an idle session", .session_busy); return}
		models := make(Arr)
		for entry in arr(data["models"]) {
			m := obj(entry)
			if v := str(m["resolvedModel"]); valid_selection(v) {
				append(&models, Obj{"id" = v, "levels" = m["supportedEffortLevels"]})
			}
		}
		if native_stage(
			x,
			Obj{"commands" = native_commands(data["commands"]), "models" = models},
		) {
			claude_control(x, "get_settings")
		}
		return
	}
	meta := obj(decode(strings.clone(x.state.(Opening).snapshot)))
	settings := obj(data["applied"])
	if settings ==
	   nil {disconnect(x, "Claude did not return applied settings", .config_unconfirmed); return}
	meta["model"] = settings["model"]
	meta["effort"] = settings["effort"]
	models, levels := make(Arr), make(Arr)
	seen: map[string]bool
	for entry in arr(meta["models"]) {
		m := obj(entry)
		id := str(m["id"])
		if seen[id] {continue}
		seen[id] = true
		append(&models, id)
		if id == str(meta["model"]) {levels = arr(m["levels"])}
	}
	native_ready(x, meta, models, levels)
}

claude_progress :: proc(x: ^Agent, w: ^Running, m: Obj, batch: ^bool) -> bool {
	kind := str(m["type"])
	if kind != "assistant" && kind != "user" {return false}
	if id := str(m["session_id"]); id != "" && id != x.native {return false}
	if kind == "assistant" {
		state := &w.progress.(Claude_Work)
		switch str(m["error"]) {
		case "authentication_failed":
			state.fault = .auth_required
		case "rate_limit":
			state.fault = .rate_limited
		case "billing_error":
			state.fault = .quota_exceeded
		case:
			state.fault = .none
		}
	}
	for item in arr(obj(m["message"])["content"]) {
		b := obj(item)
		switch str(b["type"]) {
		case "tool_use":
			native_tool(x, batch, str(b["id"]), str(b["name"]), false)
		case "tool_result":
			native_tool(
				x,
				batch,
				str(b["tool_use_id"]),
				"",
				true,
				b["is_error"].(bool) or_else false,
			)
		}
	}
	return true
}

claude_receive :: proc(x: ^Agent, m: Obj) {
	kind := str(m["type"])
	if kind == "" {disconnect(x, "invalid Claude frame"); return}
	if id := str(m["session_id"]);
	   id != "" && id != x.native {disconnect(x, "Claude session changed"); return}
	w := active(x)
	switch kind {
	case "control_response":
		claude_control_response(x, obj(m["response"]))
	case "control_cancel_request":
		withdraw_permission(x, m["request_id"])
	case "control_request":
		r, id := obj(m["request"]), m["request_id"]
		name := str(r["tool_name"])
		if str(r["subtype"]) == "can_use_tool" {
			if name == "AskUserQuestion" {ask(x, id, r); return}
			if name == "ExitPlanMode" ||
			   name == "EnterPlanMode" ||
			   !valid_selection(name) ||
			   obj(r["input"]) == nil {
				native_choice(x, id, "", nil)
				if w != nil {event(x.sid, dec(w.turn), "unsupported_request", clip(name, 128))}
				return
			}
			native_permission(x, id, name, r)
		} else {
			write_line(
				&x.io,
				encode(
					Obj {
						"type" = "control_response",
						"response" = Obj {
							"request_id" = id,
							"subtype" = "error",
							"error" = "unsupported control request",
						},
					},
				),
			)
		}
	case "result":
		if w ==
		   nil {disconnect(x, "Claude terminated during setup or outside a turn", .native_error); return}
		if str(m["session_id"]) !=
		   x.native {disconnect(x, "missing Claude result identity"); return}
		usage := obj(m["usage"])
		native_usage(
			x,
			usage["input_tokens"],
			usage["output_tokens"],
			"turn",
			usage["cache_read_input_tokens"],
		)
		success := str(m["subtype"]) == "success" && !(m["is_error"].(bool) or_else true)
		reason := str(m["stop_reason"])
		if !success {
			if w.progress.(Claude_Work).interrupted && reason == "" {
				complete(x, {.cancelled, "cancelled", ""}); return
			}
			fault := w.progress.(Claude_Work).fault
			if fault == .none {fault = .native_error}
			switch str(m["api_error_status"]) {
			case "authentication_failed":
				fault = .auth_required
			case "rate_limit":
				fault = .rate_limited
			}
			why := "Claude reported a turn error"
			if fault == .auth_required {why = "Claude requires authentication"}
			native_failure(x, why, fault)
			return
		}
		answer, valid := m["result"].(string)
		if !valid {disconnect(x, "missing Claude result"); return}
		if !native_answer(x, answer) {return}
		if reason != "" && reason != "end_turn" && reason != "stop_sequence" {
			complete(x, {.incomplete, clip(reason, 128), ""}); return
		}
		complete(x, {.done, "end_turn", ""})
	}
}
