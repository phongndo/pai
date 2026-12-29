#+feature dynamic-literals
package pai

import "core:strings"

Codex_Work :: struct {
	id:        string,
	compact:   bool,
	steer_seq: int,
	ack:       bool,
	deadline:  int,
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
		if native_stage(
			x,
			meta,
			.Model,
		) {write_line(&x.io, encode(Obj{"id" = "pai-account", "method" = "account/read", "params" = Obj{"refreshToken" = false}}))
			request(x, "model/list", Obj{"limit" = i64(100)})}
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
	if w.ack {w.deadline = 0}
	if w.id == "" {
		w.id = keep(id)
		if _, stopping := x.state.(Cancelling); stopping {native_cancel(x)}
	}
	return true
}

codex_progress :: proc(x: ^Agent, w: ^Running, m: Obj, batch: ^bool) -> bool {
	if "id" in m {return false}
	p := obj(m["params"])
	id := w.progress.(Codex_Work).id
	if id == "" || str(p["turnId"]) != id || str(p["threadId"]) != x.native {return false}
	method := str(m["method"])
	switch method {
	case "item/started", "item/completed":
		item := obj(p["item"])
		kind := str(item["type"])
		switch kind {
		case "commandExecution",
		     "fileChange",
		     "mcpToolCall",
		     "dynamicToolCall",
		     "webSearch",
		     "collabAgentToolCall":
			status := str(item["status"])
			native_tool(
				x,
				batch,
				str(item["id"]),
				kind,
				method == "item/completed",
				status == "failed" || status == "declined",
			)
		case:
			return false
		}
	case "thread/tokenUsage/updated":
		begin_progress(batch)
		tokens := obj(p["tokenUsage"])
		context_report(x, w.turn, obj(tokens["last"])["totalTokens"], tokens["modelContextWindow"])
		usage := obj(tokens["total"])
		native_usage(
			x,
			usage["inputTokens"],
			usage["outputTokens"],
			"thread",
			usage["cachedInputTokens"],
		)
	case "turn/plan/updated":
		begin_progress(batch)
		items := make(Arr)
		for item in arr(p["plan"]) {
			status := str(obj(item)["status"])
			append(&items, Obj{"status" = "in_progress" if status == "inProgress" else status})
		}
		event(x.sid, dec(w.turn), "plan_update", "", encode(plan_progress(Obj{"entries" = items})))
	case:
		return false
	}
	return true
}

codex_done :: proc(x: ^Agent, t: Obj) {
	switch str(t["status"]) {
	case "completed":
		if active(x).progress.(Codex_Work).compact {
			event(x.sid, dec(active(x).turn), "context", "compacted")
			complete(x, {.done, "compacted", ""})
			return
		}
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
		if tag := str(m["id"]); tag == "pai-account" {
			res := obj(m["result"])
			if obj(res["account"]) !=
			   nil {x.account = .Present} else if required, ok := res["requiresOpenaiAuth"].(bool); ok {x.account = .Required if required else .Optional}
			return
		} else if strings.has_prefix(tag, "steer-") {steer_reply(x, tag, m); return}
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
		if w.progress.(Codex_Work).compact {
			if _, valid := m["result"].(Obj);
			   !valid {disconnect(x, "malformed compact acknowledgement"); return}
			t := &w.progress.(Codex_Work)
			t.ack = true
			if t.id != "" {t.deadline = 0}
			return
		}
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
		if method == "item/tool/requestUserInput" {
			ask(
				x,
				m["id"],
				p,
				own &&
				w != nil &&
				w.progress.(Codex_Work).id != "" &&
				str(p["turnId"]) == w.progress.(Codex_Work).id,
			)
			return
		}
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
		if !t.ack ||
		   t.id == "" ||
		   t.id != str(turn["id"]) {disconnect(x, "unmatched Codex completion"); return}
		codex_done(x, turn)
		return
	}
	if t.id == "" || str(p["turnId"]) != t.id {return}
	// An oversized answer can disconnect the worker. Keep it outside
	// the transaction for progress-only notifications.
	if method == "item/completed" {
		item := obj(p["item"])
		if str(item["type"]) == "agentMessage" && str(item["phase"]) != "commentary" {
			native_answer(x, str(item["text"]))
		}
	}
}

// A steer is a side request scoped to an already acknowledged turn.
// Its event sequence doubles as the RPC correlation ID. Never retry it.
steer :: proc(c: ^Client, x: ^Agent, r: Request) {
	if r.turn == "" ||
	   !valid_message(r.message) ||
	   len(r.message) > 4096 ||
	   r.key != "" ||
	   r.ticket != "" ||
	   r.option != "" ||
	   command_name(r.message) != "" {
		fail(c, "steering requires an exact turn and 1..4096 bytes of plain text", 2); return
	}
	if x == nil {fail(c, "session offline", 1, .session_offline); return}
	if x.driver !=
	   .codex {fail(c, "driver cannot target an exact turn", 1, .driver_unsupported); return}
	w, running := x.state.(Running)
	if !running || w.turn != num(r.turn) {fail(c, "turn not active", 3, .turn_not_active); return}
	t := &active(x).progress.(Codex_Work)
	if t.compact ||
	   !t.ack ||
	   t.id == "" ||
	   t.steer_seq != 0 ||
	   one("select ticket from pending where id=?", x.sid) != nil {
		fail(c, "turn not ready for steering", 1, .session_busy); return
	}
	event(x.sid, r.turn, "steer_requested", r.message, encode(Obj{"sender" = r.sender}))
	seq := one("select last_insert_rowid() seq")["seq"]
	t.steer_seq = num(seq)
	write_line(
		&x.io,
		encode(
			Obj {
				"id" = cat("steer-", seq),
				"method" = "turn/steer",
				"params" = Obj {
					"threadId" = x.native,
					"expectedTurnId" = t.id,
					"input" = Arr {
						Obj{"type" = "text", "text" = r.message, "text_elements" = Arr{}},
					},
				},
			},
		),
	)
	reply(c, Obj{"status" = "steer_requested", "ref" = cat(x.sid, ":", r.turn), "seq" = seq})
}

steer_reply :: proc(x: ^Agent, tag: string, m: Obj) {
	w := active(x)
	if w == nil {return}
	t := &w.progress.(Codex_Work)
	if t.steer_seq == 0 || tag != cat("steer-", dec(t.steer_seq)) {return}
	kind := "steer_uncertain"
	if "error" in m && !("result" in m) {kind = "steer_failed"}
	if !("error" in m) && str(obj(m["result"])["turnId"]) == t.id {kind = "steered"}
	event(x.sid, dec(w.turn), kind, dec(t.steer_seq))
	t.steer_seq = 0
}
