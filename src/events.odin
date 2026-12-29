#+feature dynamic-literals
package pai

import "core:encoding/json"
import "core:strings"

json_null :: proc(v: Val) -> bool {
	_, explicit := v.(json.Null)
	return v == nil || explicit
}

// Keep ACP patches as patches. Absence differs from an explicit null.
// Only these scalar fields belong in durable history.
tool_patch :: proc(u: Obj) -> Obj {
	o := make(Obj, 4)
	fields := []string{"toolCallId", "title", "kind", "status"}
	for key in fields {
		value, ok := u[key]
		if !ok {continue}
		if s, valid := value.(string); valid {
			o[key] = clip(s, 256)
		} else if json_null(value) {o[key] = nil}
	}
	return o
}

plan_progress :: proc(u: Obj) -> Obj {
	completed, running := i64(0), i64(0)
	entries := arr(u["entries"])
	for v in entries {
		switch str(obj(v)["status"]) {
		case "completed":
			completed += 1
		case "in_progress":
			running += 1
		}
	}
	return Obj {
		"plan_id" = clip(str(u["planId"]), 256),
		"total" = i64(len(entries)),
		"completed" = completed,
		"in_progress" = running,
	}
}

// The raw ACP request is available only while the ticket is live. Show
// callers the same safe choices the operator path actually accepts.
permission_info :: proc(params: Obj) -> Obj {
	title := str(params["title"])
	if title == "" {title = str(obj(params["toolCall"])["title"])}
	choices := make(Arr)
	seen: map[string]bool
	for v in arr(params["options"]) {
		o := obj(v)
		id, kind := str(o["optionId"]), str(o["kind"])
		if !valid_selection(id) || seen[id] {return nil}
		seen[id] = true
		if kind == "allow_once" || kind == "reject_once" {
			append(&choices, Obj{"id" = id, "kind" = kind, "name" = clip(str(o["name"]), 256)})
		}
	}
	return Obj{"title" = clip(title, 256), "choices" = choices}
}

history :: proc(id, turn: string, limit: int) -> Obj {
	// Keep both equality terms visible to the by_turn index. Its implicit
	// rowid is the event sequence, so old turns need no scan or sort.
	rows: [dynamic]Row
	if turn == "" {
		rows = query("select * from feed where id=? order by seq desc limit ?", id, dec(limit))
	} else {
		rows = query(
			"select * from feed where id=? and turn=? order by seq desc limit ?",
			id,
			turn,
			dec(limit),
		)
	}
	return Obj{"events" = event_rows(rows[:])}
}

event_rows :: proc(rows: []Row) -> Arr {
	events := make(Arr, 0, len(rows))
	for r in rows {
		kind := r["kind"]
		detail := r["detail"]
		category := "session" if r["turn"] == "" else "turn"
		data := make(Obj)
		if r["data"] != "" {data = obj(decode(r["data"]))}
		switch kind {
		case "tool_call", "tool_call_update":
			category = "tool"
			// Derive the human summary on bounded reads. Old events only have detail.
			if r["data"] != "" {
				fields := []string {
					str(data["toolCallId"]),
					str(data["status"]),
					str(data["title"]),
				}
				detail = clip(strings.join(fields, " "), 512)
			}
		case "question", "answered", "question_cancelled":
			category = "question"
			if kind == "question" {data["ticket"] = r["seq"]}
		case "context":
			category = "context"
		case "usage":
			category = "usage"
		case "plan", "plan_update", "plan_removed":
			category = "progress"
		case "permission", "permission_cancelled", "selected":
			category = "permission"
			if kind == "permission" {data["ticket"] = r["seq"]}
		case "done", "cancelled", "incomplete", "uncertain", "failed":
			if r["turn"] != "" {
				category = "completion"
				data["status"] = kind
				data["reason"] = r["detail"]
			}
		}
		append(
			&events,
			Obj {
				"id" = r["id"],
				"event" = r["event"],
				"seq" = r["seq"],
				"turn" = r["turn"],
				"kind" = kind,
				"detail" = detail,
				"at" = r["at"],
				"type" = category,
				"data" = data,
			},
		)
	}
	return events
}

// Notifications enter only the event stream, even for a dormant worker.
notify :: proc(c: ^Client, r: Request) {
	if r.turn != "" ||
	   !valid_message(r.message) ||
	   len(r.message) > 4096 ||
	   r.ticket != "" ||
	   r.option != "" {
		fail(c, "notifications require a session and 1..4096 bytes of text", 2); return
	}
	if r.key != "" {
		prior := one(
			"select e.seq,e.detail from notices n join events e on n.seq=e.seq where n.id=? and n.sender=? and n.key=?",
			r.id,
			r.sender,
			r.key,
		)
		if prior != nil {
			if prior["detail"] !=
			   r.message {fail(c, "key already used with different notification", 2, .key_conflict); return}
			reply(c, Obj{"id" = r.id, "seq" = prior["seq"], "status" = "notified"})
			return
		}
	}
	query("begin")
	event(r.id, "", "notification", r.message, encode(Obj{"sender" = r.sender}))
	seq := one("select last_insert_rowid() seq")["seq"]
	if r.key != "" {query("insert into notices values(?,?,?,?)", r.id, r.sender, r.key, seq)}
	query("commit")
	reply(c, Obj{"id" = r.id, "seq" = seq, "status" = "notified"})
}

// Use the native window estimate. Cumulative billing totals do not
// describe the current context, especially after a compaction.
context_report :: proc(x: ^Agent, turn: int, used, window: Val) {
	n, known := used.(i64)
	size, ok := window.(i64)
	if !ok || size <= 0 || (!json_null(used) && (!known || n < 0)) {return}
	event(x.sid, dec(turn), "context", "", encode(Obj{"tokens" = used, "window" = size}))
}

// ACP reports session occupancy and optional cumulative cost. These
// aren't per-turn input/output usage. Keep only the public scalar fields.
acp_sample :: proc(u: Obj, version: int) -> Obj {
	sample := make(Obj, 3)
	for k in ([]string{"size", "used"}) {
		value, found := u[k]
		if !found && version == 2 {continue}
		if (!json_null(value) || version == 1) && (value.(i64) or_else -1) < 0 {return nil}
		sample["window" if k == "size" else "tokens"] = value
	}
	if raw, found := u["cost"]; found {
		if json_null(raw) {sample["cost"] = nil} else {
			cost := obj(raw)
			unit := str(cost["currency"])
			amount := cost["amount"]
			valid := false
			#partial switch n in amount {
			case i64:
				valid = n >= 0
			case f64:
				valid = n >= 0 && n <= max(f64)
			}
			if valid && valid_message(unit) && len(unit) <= 32 {
				sample["cost"] = Obj {
					"amount"   = amount,
					"currency" = unit,
				}
			} else {return nil}
		}
	}
	return sample
}

context_view :: proc(sample: Obj) -> Val {
	if (sample["window"].(i64) or_else 0) <= 0 {return nil}
	return Obj{"tokens" = sample["tokens"], "window" = sample["window"]}
}

last_context :: proc(id: string) -> (Row, Obj) {
	report := one(
		"select seq,turn,data,at from events where id=? and kind='context' order by seq desc limit 1",
		id,
	)
	return report, obj(decode(report["data"]))
}

record_sample :: proc(x: ^Agent, sample: Obj) {
	if len(sample) == 0 {return}
	out := sample
	// V2 patches only fields present, including explicit nulls.
	if x.protocol == 2 {
		_, previous := last_context(x.sid)
		for k, v in previous {if k not_in out {out[k] = v}}
	}
	turn := ""
	if work := active(x); work != nil {turn = dec(work.turn)}
	event(x.sid, turn, "context", "", encode(out))
}
