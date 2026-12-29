#+feature dynamic-literals
package pai

import "core:strings"

// The cursor is exclusive. Stop before the next turn, even if there
// were no matches. A client never needs to download a transcript.
search_history :: proc(c: ^Client, r: Request) {
	upper := num(r.after) - 1 if r.after != "" else max(int)
	rows: [dynamic]Row
	if r.scope == "--project" {
		rows = query(
			`select turn from project_turns where project=(select project from projects where cwd=?)
			and turn<=? order by turn desc limit 65`,
			r.cwd,
			dec(upper),
		)
	} else if r.turn != "" {
		rows = query("select turn from turns where id=? and pruned='' and turn=?", r.id, r.turn)
	} else {
		rows = query(
			"select turn from turns where id=? and pruned='' and turn<=? order by turn desc limit 65",
			r.id,
			dec(upper),
		)
	}
	matches := make(Arr)
	before := ""
	scanned := 0
	budget := 2 * 1024 * 1024
	for row, i in rows {
		if i == 64 || len(matches) == r.limit || budget <= 0 {before = rows[i - 1]["turn"]; break}
		scanned += 1
		// The index is only a candidate list. Check workspace membership
		// again at the point of reading text.
		body := one(
			`select t.id,t.status,
            case when ?3!='result' then t.prompt end prompt,
            case when ?3!='prompt' then t.result end result
            from turns t join sessions s on s.id=t.id
			where t.turn=?1 and s.cwd=?2 and t.pruned=''`,
			row["turn"],
			r.cwd,
			r.field,
		)
		if body == nil {continue}
		// Each prompt is <=64 KiB, each answer <=1 MiB. Always finish
		// the current turn so the cursor needs no per-field state.
		budget -= len(body["prompt"]) + len(body["result"])
		for field in ([]string{"prompt", "result"}) {
			if r.field != "" && r.field != field {continue}
			value := body[field]
			offset := strings.index(value, r.message)
			if offset < 0 {continue}
			start := max(0, offset - 96)
			for start < offset && value[start] & 0xc0 == 0x80 {start += 1}
			end := min(len(value), offset + len(r.message) + 160)
			for end > offset + len(r.message) &&
			    end < len(value) &&
			    value[end] & 0xc0 == 0x80 {end -= 1}
			append(
				&matches,
				Obj {
					"ref" = cat(body["id"], ":", row["turn"]),
					"status" = body["status"],
					"field" = field,
					"offset_bytes" = i64(offset),
					"excerpt" = value[start:end],
					"truncated" = start > 0 || end < len(value),
				},
			)
			break
		}
	}
	reply(
		c,
		Obj {
			"matches" = matches,
			"scanned" = i64(scanned),
			"before" = before,
			"truncated" = before != "",
		},
	)
}

// Usage reports have different units of aggregation. Codex publishes
// thread snapshots, Claude reports a turn, Pi reports each message.
// Keep snapshots intact and never present an incomplete sum as a total.
usage_report :: proc(id, turn: string) -> Val {
	rows := query(
		`select data from events indexed by turn_signals where ` +
		NON_TOOL +
		` and id=? and turn=? and kind='usage'
		order by seq desc limit 257`,
		id,
		turn,
	)
	if len(rows) == 0 {return nil}
	latest := obj(decode(rows[0]["data"]))
	switch str(latest["scope"]) {
	case "thread", "turn":
		if (latest["input_tokens"].(i64) or_else -1) < 0 ||
		   (latest["output_tokens"].(i64) or_else -1) < 0 {return nil}
		return latest
	case "message":
	// Sum complete message reports below.
	case:
		return nil
	}
	if len(rows) > 256 {return Obj{"scope" = "message", "truncated" = true}}
	input, output := i64(0), i64(0)
	for row in rows {
		data := obj(decode(row["data"]))
		i := data["input_tokens"].(i64) or_else -1
		o := data["output_tokens"].(i64) or_else -1
		if str(data["scope"]) != "message" ||
		   i < 0 ||
		   o < 0 ||
		   i > max(i64) - input ||
		   o > max(i64) - output {return nil}
		input += i
		output += o
	}
	return Obj {
		"scope" = "message",
		"reports" = i64(len(rows)),
		"input_tokens" = input,
		"output_tokens" = output,
	}
}

progress :: proc(r: Request, s: Row) -> Obj {
	data := Obj {
		"id"         = r.id,
		"status"     = s["status"],
		"active_ref" = s["active_ref"],
		"queued"     = s["queued"],
		"progress"   = nil,
	}
	for k in ([]string{"name", "model", "effort"}) {if s[k] != "" {data[k] = s[k]}}
	turn := r.turn
	if turn == "" {_, turn = ref_parts(s["active_ref"])}
	if turn ==
	   "" {turn = one("select turn from turns where id=? order by turn desc limit 1", r.id)["turn"]}
	if turn == "" {return data}
	data["ref"] = cat(r.id, ":", turn)
	data["progress"] = turn_progress(r.id, turn)
	return data
}

turn_progress :: proc(id, turn: string) -> Obj {
	t := one(
		`select status,pruned,length(cast(prompt as blob)) prompt_bytes,
		length(cast(result as blob)) result_bytes,unixepoch() now,
        (select count(*) from events where id=?1 and turn=?2 and kind='tool_call') tool_calls
        from turns where id=?1 and turn=?2`,
		id,
		turn,
	)
	p := Obj {
		"status" = t["status"],
		"pruned" = t["pruned"] != "",
		"usage"  = nil,
	}
	if t["pruned"] != "" {return p}
	p["prompt_bytes"] = i64(num(t["prompt_bytes"]))
	p["result_bytes"] = i64(num(t["result_bytes"]))
	p["usage"] = usage_report(id, turn)
	p["tool_calls"] = i64(num(t["tool_calls"]))
	report := one(
		`select data from events indexed by turn_signals where ` +
		NON_TOOL +
		` and id=? and turn=? and kind='context' order by seq desc limit 1`,
		id,
		turn,
	)
	if report != nil {
		if view := context_view(obj(decode(report["data"]))); view != nil {p["context"] = view}
	}
	last := one(
		"select seq,kind,at from events where id=? and turn=? order by seq desc limit 1",
		id,
		turn,
	)
	plan := one(
		`select kind,data from events indexed by turn_signals where ` +
		NON_TOOL +
		` and id=? and turn=? and kind in ('plan','plan_update','plan_removed') order by seq desc limit 1`,
		id,
		turn,
	)
	if plan != nil && plan["kind"] != "plan_removed" {p["plan"] = decode(plan["data"])}
	if pending := one(
		"select kind,ticket from pending where id=? and turn=? order by ticket limit 1",
		id,
		turn,
	); pending != nil {
		p["blocked_on"] = pending["kind"]
		p["ticket"] = pending["ticket"]
	}
	now := num(t["now"])
	if last != nil {
		p["last_event"] = last["kind"]
		p["seq"] = last["seq"]
		p["seconds_since_event"] = i64(max(0, now - num(last["at"])))
	}
	times := one(
		`select min(case when kind='queued' then at end) queued,
		min(case when kind='running' then at end) started,
		max(case when kind=?3 then at end) ended from events indexed by turn_signals
		where ` +
		NON_TOOL +
		` and id=?1 and turn=?2 and kind in ('queued','running',?3)`,
		id,
		turn,
		t["status"],
	)
	end := now
	if t["status"] == "cancelling" && times["ended"] != "" {
		p["cancelling_seconds"] = i64(max(0, now - num(times["ended"])))
	}
	if t["status"] != "running" && t["status"] != "queued" && t["status"] != "cancelling" {
		if times["ended"] == "" {return p}
		end = num(times["ended"])
	}
	if times["queued"] != "" {p["elapsed_seconds"] = i64(max(0, end - num(times["queued"])))}
	if times["started"] != "" {
		p["run_seconds"] = i64(max(0, end - num(times["started"])))
		if times["queued"] !=
		   "" {p["queue_seconds"] = i64(max(0, num(times["started"]) - num(times["queued"])))}
	}
	return p
}
