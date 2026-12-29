#+feature dynamic-literals
package pai

// v1 returns the outcome in the prompt reply. v2 separates insertion,
// user-message identity and foreground activity. The reply may arrive last.
Completion :: struct {
	outcome:         Outcome,
	reason, failure: string,
}
Inserted :: struct {
	id: string,
}
Rejected :: struct {
	result: Completion,
}
Ended :: struct {
	result:   Completion,
	deadline: int,
}
Working :: struct {}
Message :: struct {
	id:   string,
	text: [dynamic]byte,
}
Foreground :: struct {
	reply:         union {
		Inserted,
		Rejected,
	},
	activity:      union {
		Working,
		Ended,
	},
	echo:          string,
	messages:      [dynamic]Message,
	size:          int,
	quota_message: int,
}

completion :: proc(x: ^Agent, reason: string, err: Obj) -> Completion {
	if err != nil {
		msg := rpc_message(err)
		fault := acp_fault(x, err)
		status := Outcome.cancelled if fault == .turn_cancelled else Outcome.failed
		return {status, msg, encode(problem(fault, msg, err["code"]))}
	}
	switch reason {
	case "end_turn":
		if msg := acp_quota_reason(active(x)); msg != "" {
			return {.failed, msg, encode(problem(.quota_exceeded, msg))}
		}
		return {.done, reason, ""}
	case "cancelled":
		return {.cancelled, reason, ""}
	case "error":
		return {.failed, reason, ""}
	case "":
		return {.incomplete, "no stop reason", ""}
	}
	return {.incomplete, clip(reason, 512), ""}
}

complete :: proc(x: ^Agent, result: Completion) {
	query("begin")
	finish(x, active(x), result.outcome, result.reason, result.failure)
	commit_mailbox(x)
}

retain_completion :: proc(r: Completion) -> Completion {
	return {r.outcome, keep(r.reason), keep(r.failure)}
}

free_completion :: proc(r: Completion) {
	delete(r.reason, heap)
	delete(r.failure, heap)
}

release_foreground :: proc(f: ^Foreground) {
	switch r in f.reply {
	case Inserted:
		delete(r.id, heap)
	case Rejected:
		free_completion(r.result)
	case nil:
	}
	if end, ok := f.activity.(Ended); ok {free_completion(end.result)}
	for m in f.messages {delete(m.id, heap); delete(m.text)}
	delete(f.messages)
	delete(f.echo, heap)
	free(f, heap)
}

reconcile :: proc(x: ^Agent, f: ^Foreground) {
	switch response in f.reply {
	case nil:
		return
	case Inserted:
		if f.echo == "" {return}
		if response.id != f.echo {disconnect(x, "ACP insertion id mismatch"); return}
		if end, ok := f.activity.(Ended); ok {complete(x, end.result)}
	case Rejected:
		// A foreground hook may still be running after a rejected prompt.
		if f.echo != "" {disconnect(x, "ACP rejected an inserted prompt"); return}
		if _, busy := f.activity.(Working); !busy {complete(x, response.result)}
	}
}

prompt_reply :: proc(x: ^Agent, res, err: Obj) {
	f := active(x).progress.(^Foreground) or_else nil
	if f == nil {
		reason := str(res["stopReason"])
		if reason == "" && err == nil {disconnect(x, "missing ACP stopReason"); return}
		complete(x, completion(x, reason, err))
		return
	}
	if f.reply != nil {disconnect(x, "duplicate ACP prompt response"); return}
	if err != nil {
		f.reply = Rejected{retain_completion(completion(x, "", err))}
	} else {
		id := str(res["messageId"])
		if !valid_selection(id) {disconnect(x, "invalid ACP insertion id"); return}
		f.reply = Inserted{keep(id)}
	}
	reconcile(x, f)
}

foreground_state :: proc(x: ^Agent, u: Obj) {
	state := str(u["state"])
	work := active(x)
	if work == nil {
		// Do not steer or mix a native background follow-up into a Pai turn.
		if state != "idle" {disconnect(x, "unowned ACP foreground work", .session_busy)}
		return
	}
	f := work.progress.(^Foreground)
	switch state {
	case "running", "requires_action":
		if _, ended := f.activity.(Ended);
		   ended {disconnect(x, "overlapping ACP foreground work"); return}
		f.activity = Working{}
	case "idle":
		// Initial idle snapshots cannot finish a prompt.
		if _, busy := f.activity.(Working); !busy {return}
		r := completion(x, str(u["stopReason"]), obj(u["error"]))
		f.activity = Ended{retain_completion(r), ms() + 60000}
		reconcile(x, f)
	case:
		disconnect(x, "unknown ACP foreground state")
	}
}

foreground_message :: proc(x: ^Agent, u: Obj, kind: string) {
	f := active(x).progress.(^Foreground) or_else nil
	id := str(u["messageId"])
	if !valid_selection(id) {disconnect(x, "invalid ACP message id"); return}
	if kind == "user_message" || kind == "user_message_chunk" {
		if f.echo == "" {f.echo = keep(id)}
		if f.echo != id {disconnect(x, "ambiguous ACP user messages"); return}
		reconcile(x, f)
		return
	}
	if _, ended := f.activity.(Ended); ended {return}
	// A full message replaces accumulated chunks in place. Keep first-seen
	// order even for interleaved streams. Only plaintext enters the answer.
	idx := -1
	for &item, i in f.messages {if item.id == id {idx = i; break}}
	if idx < 0 {
		if len(f.messages) >= 256 {disconnect(x, "too many ACP messages", .resource_limit); return}
		f.messages.allocator = heap
		append(&f.messages, Message{id = keep(id), text = make([dynamic]byte, 0, 0, heap)})
		idx = len(f.messages) - 1
	}
	m := &f.messages[idx]
	blocks := arr(u["content"])
	if kind == "agent_message" {
		f.size -= len(m.text)
		delete(m.text)
		m.text = make([dynamic]byte, 0, 0, heap)
	} else {blocks = Arr{u["content"]}}
	saw_text := false
	for b in blocks {
		content := obj(b)
		if str(content["type"]) != "text" {
			f.quota_message = 0
			continue
		}
		t := str(content["text"])
		if f.size + len(t) >
		   1024 * 1024 {disconnect(x, "answer exceeds 1 MiB", .resource_limit); return}
		append(&m.text, ..transmute([]byte)t)
		f.size += len(t)
		if len(t) > 0 {saw_text = true}
	}
	if saw_text {
		text := string(m.text[:])
		if acp_quota_banner(text) {
			f.quota_message = idx + 1
		} else if len(text) > 0 {
			f.quota_message = 0
		}
	}
}
