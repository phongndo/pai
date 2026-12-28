#+feature dynamic-literals
package pai

import "core:strings"

// Preserve the original request only in the live ticket. Project a common,
// ordered list of choices. Never turn a question into a tool approval.
question_list :: proc(driver: Driver, raw: Obj) -> Arr {
	items := arr(raw["questions"])
	if driver == .claude {items = arr(obj(raw["input"])["questions"])}
	if driver == .pi {
		if raw["timeout"] != nil {return nil}
		items = Arr{Obj{"question" = raw["title"], "options" = raw["options"]}}
	}
	if len(items) == 0 || len(items) > 8 {return nil}
	seen: map[string]bool
	questions := make(Arr)
	for v in items {
		q := obj(v)
		title := str(q["question"])
		key := str(q["id"]) if driver == .codex else title
		if !valid_selection(key) || seen[key] || !valid_selection(title) {return nil}
		seen[key] = true
		fields := []string{"isSecret", "multiSelect"}
		for field in fields {
			if field in q && (q[field].(bool) or_else true) {return nil}
		}
		entries := arr(q["options"])
		if len(entries) == 0 || len(entries) > 16 {return nil}
		choices := make(Arr)
		labels: map[string]bool
		for item, i in entries {
			label := str(item) if driver == .pi else str(obj(item)["label"])
			if !valid_selection(label) || labels[label] {return nil}
			labels[label] = true
			append(
				&choices,
				Obj {
					"number" = i64(i + 1),
					"label" = label,
					"description" = str(obj(item)["description"]),
				},
			)
		}
		append(&questions, Obj{"id" = key, "question" = title, "choices" = choices})
	}
	return questions
}

ask :: proc(x: ^Agent, id: Val, raw: Obj, owned := true) {
	w, running := x.state.(Running)
	_, numeric := id.(i64)
	if !valid_selection(str(id)) &&
	   !(numeric && x.driver == .codex) {disconnect(x, "invalid question id"); return}
	if one("select ticket from pending where id=? and rpc=?", x.sid, encode(id)) !=
	   nil {disconnect(x, "duplicate question id"); return}
	body := encode(raw)
	if !running || !owned || len(body) > 65536 || len(question_list(x.driver, raw)) == 0 {
		question_reply(x, id, nil, nil)
		if running && owned {event(x.sid, dec(w.turn), "unsupported_request", "question")}
		return
	}
	query("begin")
	event(x.sid, dec(w.turn), "question")
	query(
		"insert into pending values(last_insert_rowid(),?,?,?,?,'question')",
		x.sid,
		dec(w.turn),
		encode(id),
		body,
	)
	query("commit")
}

answer :: proc(c: ^Client, x: ^Agent, t: Row, picks: string) {
	raw := obj(decode(t["params"]))
	questions := question_list(x.driver, raw)
	nums := strings.split(picks, ",")
	if len(nums) !=
	   len(questions) {fail(c, "need one selection per question", 1, .invalid_option); return}
	answers := make(Obj)
	for q, i in questions {
		items := arr(obj(q)["choices"])
		n := num(nums[i])
		if !valid_turn(nums[i]) ||
		   n < 1 ||
		   n > len(items) {fail(c, "invalid question choice", 1, .invalid_option); return}
		label := obj(items[n - 1])["label"]
		key := str(obj(q)["id"])
		if x.driver == .codex {answers[key] = Obj {
				"answers" = Arr{label},
			}} else {answers[key] = label}
	}
	query("begin")
	query("delete from pending where ticket=?", t["ticket"])
	event(x.sid, t["turn"], "answered", t["ticket"])
	query("commit")
	question_reply(x, decode(t["rpc"]), raw, answers)
	reply(c, Obj{"ticket" = t["ticket"], "status" = "answered"})
}

question_reply :: proc(x: ^Agent, id: Val, raw, answers: Obj) {
	switch x.driver {
	case .codex:
		values := answers
		if values == nil {values = make(Obj)}
		write_line(&x.io, encode(Obj{"id" = id, "result" = Obj{"answers" = values}}))
	case .claude:
		if answers == nil {native_choice(x, id, "", nil); return}
		input := obj(raw["input"])
		input["answers"] = answers
		claude_reply(x, id, Obj{"behavior" = "allow", "updatedInput" = input})
	case .pi:
		msg := Obj {
			"type" = "extension_ui_response",
			"id"   = id,
		}
		if answers ==
		   nil {msg["cancelled"] = true} else {msg["value"] = answers[str(raw["title"])]}
		write_line(&x.io, encode(msg))
	case .acp:
		unreachable()
	}
}
