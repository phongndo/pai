#+feature dynamic-literals
package pai

import "core:strings"

Codex_Work :: struct {
	id:       string,
	ack:      bool,
	deadline: int,
}

codex_open :: proc(x: ^Agent, res: Obj) {
	if _, init := x.state.(Initializing); init {
		if !valid_selection(
			str(res["userAgent"]),
		) {disconnect(x, "invalid Codex initialization"); return}
		write_line(&x.io, encode(Obj{"method" = "initialized", "params" = Obj{}}))
		session := one(
			"select s.cwd,f.native origin from sessions s left join sessions f on f.id=s.fork_id and f.cwd=s.cwd where s.id=?",
			x.sid,
		)
		params := Obj {
			"cwd" = session["cwd"],
		}
		origin := ""
		method := "thread/start"
		if x.native != "" {
			method = "thread/resume"
			params["threadId"] = x.native
			params["excludeTurns"] = true
		} else if session["origin"] != "" {
			origin = session["origin"]
			method = "thread/fork"
			params["threadId"] = origin
			params["excludeTurns"] = true
		}
		pref := preferences(x.sid)
		if m := pref["requested_model"]; m != "" {params["model"] = m}
		if e := pref["requested_effort"]; e != "" {params["config"] = Obj {
				"model_reasoning_effort" = e,
			}}
		if native_stage(x, Obj{"origin" = origin}) {request(x, method, params)}
		return
	}
	s := x.state.(Opening)
	if s.stage == .Setup {
		thread := obj(res["thread"])
		if origin := str(obj(decode(s.snapshot))["origin"]); origin != "" {
			if str(thread["forkedFromId"]) != origin || str(thread["id"]) == origin {
				disconnect(x, "Codex did not confirm the requested fork"); return
			}
		}
		if !native_id(x, str(thread["id"])) {return}
		if str(obj(thread["status"])["type"]) != "idle" {
			disconnect(x, "Codex thread is not confirmed idle", .session_busy); return
		}
		cwd := one("select cwd from sessions where id=?", x.sid)["cwd"]
		if str(res["cwd"]) != cwd || str(thread["cwd"]) != cwd {
			disconnect(x, "Codex returned a different workspace"); return
		}
		meta := Obj {
			"model"  = res["model"],
			"effort" = res["reasoningEffort"],
			"resume" = !(thread["ephemeral"].(bool) or_else false),
		}
		if native_stage(x, meta, .Model) {request(x, "model/list", Obj{"limit" = i64(100)})}
		return
	}
	meta := obj(decode(strings.clone(s.snapshot)))
	models, levels := make(Arr), make(Arr)
	found := false
	for item in arr(res["data"]) {
		m := obj(item)
		if !valid_selection(str(m["model"])) {continue}
		append(&models, m["model"])
		if str(m["model"]) == str(meta["model"]) {
			found = true
			for effort in arr(m["supportedReasoningEfforts"]) {append(&levels, obj(effort)["reasoningEffort"])}
		}
	}
	pref := preferences(x.sid)
	if !found &&
	   pref["requested_model"] !=
		   "" {disconnect(x, "model not listed by Codex", .model_unsupported); return}
	if want := pref["requested_effort"]; want != "" {
		ok := false
		for level in levels {if str(level) == want {ok = true}}
		if !ok {disconnect(x, "effort not listed for this model", .effort_unsupported); return}
	}
	native_ready(x, meta, models, levels, meta["resume"].(bool) or_else false)
}

codex_turn_id :: proc(x: ^Agent, id: string) -> bool {
	w := &active(x).progress.(Codex_Work)
	if !valid_selection(id) || (w.id != "" && id != w.id) {
		disconnect(x, "conflicting Codex turn identity"); return false
	}
	if w.id == "" {
		w.id = keep(id)
		if _, stopping := x.state.(Cancelling); stopping {native_cancel(x)}
	}
	return true
}

codex_item :: proc(x: ^Agent, item: Obj, ended: bool) {
	kind := str(item["type"])
	switch kind {
	case "agentMessage":
		if ended && str(item["phase"]) != "commentary" {native_answer(x, str(item["text"]))}
	case "commandExecution",
	     "fileChange",
	     "mcpToolCall",
	     "dynamicToolCall",
	     "webSearch",
	     "collabAgentToolCall":
		status := str(item["status"])
		native_tool(x, str(item["id"]), kind, ended, status == "failed" || status == "declined")
	}
}

codex_done :: proc(x: ^Agent, t: Obj) {
	switch str(t["status"]) {
	case "completed":
		complete(x, {.done, "end_turn", ""})
	case "interrupted":
		complete(x, {.cancelled, "cancelled", ""})
	case "failed":
		e := obj(t["error"])
		fault := Fault.native_error
		switch str(e["codexErrorInfo"]) {
		case "usageLimitExceeded":
			fault = .quota_exceeded
		case "rateLimitExceeded":
			fault = .rate_limited
		case "unauthorized":
			fault = .auth_required
		}
		native_failure(x, str(e["message"]), fault)
	case:
		disconnect(x, "invalid Codex terminal status")
	}
}

codex_receive :: proc(x: ^Agent, m: Obj) {
	method := str(m["method"])
	if method == "" {
		id, ok := m["id"].(i64)
		if ok && id < 0 && id >= -i64(x.rpc) {return} 	// Interrupt receipt is not completion.
		if !ok || id != i64(x.rpc) || ("result" in m) == ("error" in m) {
			disconnect(x, "invalid Codex reply"); return
		}
		w := active(x)
		if _, idle := x.state.(Idle);
		   idle ||
		   (w != nil &&
				   w.progress.(Codex_Work).ack) {disconnect(x, "duplicate Codex reply"); return}
		if "error" in m {
			if w != nil &&
			   w.progress.(Codex_Work).id !=
				   "" {disconnect(x, "Codex rejected a started turn"); return}
			err := obj(m["error"])
			if _, valid := err["code"].(i64);
			   !valid {disconnect(x, "malformed Codex error"); return}
			native_failure(x, str(err["message"]))
			return
		}
		res := obj(m["result"])
		if w == nil {codex_open(x, res); return}
		if codex_turn_id(
			x,
			str(obj(res["turn"])["id"]),
		) {t := &w.progress.(Codex_Work); t.ack = true; t.deadline = 0}
		return
	}
	p := obj(m["params"])
	w := active(x)
	own := x.native != "" && str(p["threadId"]) == x.native
	if "id" in m {
		if method == "item/commandExecution/requestApproval" ||
		   method == "item/fileChange/requestApproval" {
			if !own ||
			   w == nil ||
			   w.progress.(Codex_Work).id == "" ||
			   str(p["turnId"]) != w.progress.(Codex_Work).id ||
			   p["grantRoot"] != nil {
				native_choice(x, m["id"], "", nil)
				return
			}
			native_permission(x, m["id"], method, p)
		} else {
			write_line(
				&x.io,
				encode(
					Obj {
						"id" = m["id"],
						"error" = Obj {
							"code" = i64(-32601),
							"message" = "unsupported Codex client method",
						},
					},
				),
			)
			if own &&
			   w != nil {event(x.sid, dec(w.turn), "unsupported_request", clip(method, 128))}
		}
		return
	}
	if !own {return}
	if method == "serverRequest/resolved" {withdraw_permission(x, p["requestId"]); return}
	if method == "turn/started" {
		if w == nil {disconnect(x, "unowned Codex turn", .session_busy); return}
		codex_turn_id(x, str(obj(p["turn"])["id"]))
		return
	}
	if w == nil {return}
	t := w.progress.(Codex_Work)
	if method == "turn/completed" {
		turn := obj(p["turn"])
		if !t.ack || t.id != str(turn["id"]) {disconnect(x, "unmatched Codex completion"); return}
		codex_done(x, turn)
		return
	}
	if t.id == "" || str(p["turnId"]) != t.id {return}
	switch method {
	case "item/started", "item/completed":
		codex_item(x, obj(p["item"]), method == "item/completed")
	case "thread/tokenUsage/updated":
		usage := obj(obj(p["tokenUsage"])["total"])
		native_usage(x, usage["inputTokens"], usage["outputTokens"], "thread")
	case "turn/plan/updated":
		items := make(Arr)
		for item in arr(p["plan"]) {
			status := str(obj(item)["status"])
			append(&items, Obj{"status" = "in_progress" if status == "inProgress" else status})
		}
		event(x.sid, dec(w.turn), "plan_update", "", encode(plan_progress(Obj{"entries" = items})))
	}
}
