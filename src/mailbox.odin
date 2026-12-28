#+feature dynamic-literals
package pai


// A packet is a bounded snapshot of one chosen exchange. Source references
// remain useful when a recipient needs to retrieve an omitted detail.
packet :: proc(r: Request, ref: string) -> Obj {
	id, turn := ref_parts(ref)
	if session(id, r.cwd) == nil {return nil}
	t := get_turn(id, turn)
	if t == nil || t["status"] != "done" {return nil}
	p := Obj {
		"source"    = t["ref"],
		"workspace" = r.cwd,
		"objective" = r.objective,
		"decisions" = r.decisions,
		"artifacts" = r.artifacts,
		"open"      = r.open,
		"request"   = clip(t["prompt"], 1024),
		"result"    = clip(t["result"], 4096),
		"truncated" = len(t["prompt"]) > 1024 || len(t["result"]) > 4096,
	}
	if len(encode(p)) > 12288 {return nil}
	return p
}

read_session :: proc(c: ^Client, r: Request, s: Row) {
	switch r.mode {
	case "--config":
		options := one("select options from settings where id=?", r.id)["options"]
		reply(
			c,
			Obj {
				"id" = r.id,
				"status" = s["status"],
				"model" = s["model"],
				"effort" = s["effort"],
				"options" = decode(options if options != "" else "[]"),
			},
		)
	case "--commands":
		reply(
			c,
			Obj {
				"id" = r.id,
				"commands" = decode(s["commands"] if s["commands"] != "" else "[]"),
				"status" = s["status"],
			},
		)
	case "--events":
		rows := query(
			`select seq,turn,kind,detail,at from events where id=? and (?='' or turn=?)
			order by seq desc limit 50`,
			r.id,
			r.turn,
			r.turn,
		)
		reply(c, struct {
			events: [dynamic]Row,
		}{rows})
	case "--packet":
		p := packet(r, cat(r.id, ":", r.turn))
		if p == nil {
			fail(c, "packet requires a completed turn and at most 12 KiB")
			return
		}
		reply(c, p)
	case:
		rows: [dynamic]Row
		if r.turn != "" {
			rows = query(
				`select id||':'||turn ref,sender,status,reason,prompt,result
				from turns where id=? and turn=?`,
				r.id,
				r.turn,
			)
		} else {
			rows = query(
				`select id||':'||turn ref,sender,status,reason,prompt,substr(result,1,65537) result
				from turns where id=? order by turn desc limit ?`,
				r.id,
				dec(r.limit),
			)
		}
		if r.turn != "" && len(rows) == 0 {
			fail(c, "unknown turn", 3)
			return
		}
		for &t in rows {
			if r.turn == "" {
				t["prompt"] = clip(t["prompt"], 12288)
				t["result"] = clip(t["result"], 65536)
			}
		}
		reply(c, struct {
			id, native, status, reason, model, effort: string,
			turns:                                     [dynamic]Row,
		}{s["id"], s["native"], s["status"], s["error"], s["model"], s["effort"], rows})
	}
}

wait_for_start :: proc(c: ^Client, id: string, ref := "") {
	c.state = Starting{keep(id), keep(ref)}
}

wake :: proc(c: ^Client, immediate := false) {
	switch state in c.state {
	case Starting:
		if !dirty[state.sid] {return}
		s := one(
			"select id,native,status,error,can_load,model,effort from visible left join settings using(id) where id=?",
			state.sid,
		)
		if s["status"] == "starting" {return}
		s["ref"] = state.ref
		if s["error"] != "" {
			reply(c, s, 1)
			return
		}
		reply(c, s)
		return
	case Waiting:
		for ref in state.refs {
			id, turn := ref_parts(ref)
			if !immediate && !dirty[id] {continue}
			t := one("select status,reason from turns where id=? and turn=?", id, turn)
			status := t["status"]
			if status != "running" && status != "queued" && status != "cancelling" {
				reply(
					c,
					Row{"ref" = ref, "status" = status, "reason" = t["reason"]},
					0 if status == "done" else 5,
				)
				return
			}
			// An earlier permission on this mailbox can block the requested turn.
			if pending := one("select * from pending where id=? order by ticket limit 1", id);
			   pending != nil {
				reply(
					c,
					Obj {
						"id" = id,
						"status" = "permission",
						"ticket" = pending["ticket"],
						"ref" = cat(id, ":", pending["turn"]),
						"request" = decode(pending["params"]),
					},
					6,
				)
				return
			}
			if agent(id) == nil {
				reply(
					c,
					Row {
						"ref" = ref,
						"error" = "offline with queued work, review history before send ID --resume",
					},
					5,
				)
				return
			}
		}
	case Reading, Releasing, Writing, nil:
	}
}

wait_turns :: proc(c: ^Client, r: Request) {
	c.state = Waiting {
		refs = make([dynamic]string, 0, len(r.args), heap),
	}
	w := &c.state.(Waiting)
	if r.timeout > 0 {w.deadline = ms() + r.timeout * 1000}
	for ref in r.args {
		id, turn := ref_parts(ref)
		if !valid_ref(ref) {fail(c, "invalid wait reference", 2); return}
		t: Row
		if turn == "" {
			t = one(
				"select id||':'||turn ref from turns join sessions using(id) where id=? and cwd=? order by turn desc limit 1",
				id,
				r.cwd,
			)
		} else {
			t = one(
				"select id||':'||turn ref from turns join sessions using(id) where id=? and turn=? and cwd=?",
				id,
				turn,
				r.cwd,
			)
		}
		if t == nil {fail(c, "unknown turn", 3); return}
		append(&w.refs, keep(t["ref"]))
	}
	wake(c, true)
}

create :: proc(c: ^Client, r: Request) {
	if len(r.args) == 0 || (r.parent != "" && session(r.parent, r.cwd) == nil) {
		fail(c, "invalid executable or parent in this directory", 3)
		return
	}
	context_packet := ""
	if r.source != "" {
		p := packet(r, r.source)
		if p == nil {
			fail(c, "need a completed local turn and packet of at most 12 KiB", 3)
			return
		}
		context_packet = encode(p)
	}
	id := one("select lower(hex(randomblob(8))) id")["id"]
	query("begin")
	query(
		"insert into sessions(id,cwd,parent,program,argv) values(?,?,?,?,?)",
		id,
		r.cwd,
		r.parent,
		r.args[0],
		encode(r.args),
	)
	if r.model != "" || r.effort != "" {
		query(
			"insert into settings(id,requested_model,requested_effort) values(?,?,?)",
			id,
			r.model,
			r.effort,
		)
	}
	event(id, "", "created", r.parent)
	ref := ""
	if context_packet != "" {ref = enqueue(id, r.sender, context_packet)}
	query("commit")
	if launch(session(id, r.cwd), r.environment) == nil {
		query("update sessions set status='failed',error='launch failed' where id=?", id)
		event(id, "", "failed", "launch failed")
		reply(
			c,
			Row {
				"id" = id,
				"ref" = ref,
				"status" = "failed",
				"error" = "cannot launch ACP process",
			},
			1,
		)
		return
	}
	wait_for_start(c, id, ref)
}

// Validate the flat IPC envelope once. A prompt, a permission answer and a
// native resume are mutually exclusive, with different data and authority.
Prompt :: struct {
	text, sender, key: string,
}
Choice :: struct {
	ticket, option: string,
}
Resume :: struct {
	environment: []string,
}
Delivery :: union {
	Prompt,
	Choice,
	Resume,
}

delivery :: proc(r: Request) -> Delivery {
	if r.turn != "" {return nil}
	switch r.mode {
	case "":
		if !valid_message(r.message) || r.option != "" || r.ticket != "" {return nil}
		return Prompt{r.message, r.sender, r.key}
	case "--select":
		if r.message != "" || r.key != "" || r.ticket == "" || r.option == "" {return nil}
		return Choice{r.ticket, r.option}
	case "--resume":
		if r.message != "" || r.key != "" || r.option != "" || r.ticket != "" {return nil}
		return Resume{r.environment}
	}
	return nil
}

submit :: proc(c: ^Client, x: ^Agent, s: Row, m: Prompt) {
	// Return the original receipt even after an ambiguous disconnect. A key
	// never authorizes another attempt at agent-side effects.
	if m.key != "" {
		t := one(
			`select t.turn,t.prompt from receipts r join turns t on r.turn=t.turn
			where r.id=? and r.sender=? and r.key=?`,
			s["id"],
			m.sender,
			m.key,
		)
		if t != nil {
			if t["prompt"] != m.text {
				fail(c, "key already used with a different prompt", 2)
				return
			}
			reply(c, Row{"ref" = cat(s["id"], ":", t["turn"]), "status" = "accepted"})
			return
		}
	}
	if x == nil || s["status"] != "idle" {
		fail(c, "session unavailable, check ls and send ID --resume")
		return
	}
	if !advertised(m.text, s["commands"]) {
		fail(c, "command not advertised, check read ID --commands")
		return
	}
	query("begin")
	ref := enqueue(s["id"], m.sender, m.text, m.key)
	commit_mailbox(x)
	reply(c, Row{"ref" = ref, "status" = "accepted"})
}

stop :: proc(c: ^Client, x: ^Agent, r: Request) {
	if r.mode == "--close" {
		if x == nil {fail(c, "close requires an idle agent"); return}
		if _, idle := x.state.(Idle); !idle {
			fail(c, "close requires an idle agent")
			return
		}
		offline(x, "released")
		c.state = Releasing{x.pid}
		retire(x, true)
		return
	}
	if r.turn != "" {
		t := get_turn(r.id, r.turn)
		if t["status"] == "queued" {
			query("begin")
			query(
				"update turns set status='cancelled',reason='before dispatch' where turn=?",
				t["turn"],
			)
			event(r.id, t["turn"], "cancelled", "before dispatch")
			if x != nil && awaiting_commands(x) {
				x.state = Idle{}
				commit_mailbox(x)
			} else {
				query("commit")
			}
			reply(c, Row{"status" = "cancelled", "ref" = t["ref"]})
			return
		}
		if t["status"] != "running" {
			fail(c, "turn not active", 3)
			return
		}
	}
	if x == nil {fail(c, "no running turn", 3); return}
	work, running := x.state.(Running)
	if !running ||
	   (r.turn != "" && dec(work.turn) != r.turn) {fail(c, "no running turn", 3); return}
	cancel(x, work)
	reply(c, Row{"status" = "cancelling", "ref" = cat(r.id, ":", dec(work.turn))})
}

handle :: proc(c: ^Client, r: Request) {
	if (r.turn != "" && !valid_turn(r.turn)) || (r.source != "" && !valid_ref(r.source, true)) {
		fail(c, "invalid turn reference", 2); return
	}
	if r.sender != "" && session(r.sender, r.cwd) == nil {
		fail(c, "sender outside this directory", 3)
		return
	}
	if r.limit < 1 || r.limit > 20 || r.timeout < 0 || r.timeout > 86400 || len(r.key) > 128 {
		fail(c, "invalid request bounds", 2)
		return
	}
	if (r.model != "" && !valid_selection(r.model)) ||
	   (r.effort != "" && !valid_selection(r.effort)) {
		fail(c, "invalid model or effort", 2)
		return
	}
	if r.cmd == "wait" && (len(r.args) == 0 || len(r.args) > 64) {
		fail(c, "invalid wait targets", 2)
		return
	}
	switch r.cmd {
	case "ls":
		rows := query(
			`select id,parent,program,status,can_load,error,
			(select count(*) from turns t where t.id=s.id and t.status='queued') queued,
			(select max(turn) from turns t where t.id=s.id) latest
			from visible s where cwd=? order by created desc`,
			r.cwd,
		)
		reply(c, struct {
			sessions: [dynamic]Row,
		}{rows})
	case "new":
		create(c, r)
	case "wait":
		wait_turns(c, r)
	case:
		s: Row
		if r.cmd == "read" {
			s = one(
				"select id,native,status,error,commands,model,effort from visible left join settings using(id) where id=? and cwd=?",
				r.id,
				r.cwd,
			)
		} else if r.cmd == "send" && r.mode == "--resume" {
			s = session(r.id, r.cwd)
		} else {
			s = one("select id,status,commands from sessions where id=? and cwd=?", r.id, r.cwd)
		}
		if s == nil {
			fail(c, "unknown session in this directory", 3)
			return
		}
		switch r.cmd {
		case "send":
			x := agent(r.id)
			switch m in delivery(r) {
			case Prompt:
				submit(c, x, s, m)
			case Choice:
				if r.sender !=
				   "" {fail(c, "only an operator can answer a live permission request"); return}
				select_option(c, x, m)
			case Resume:
				if closing(r.id) {fail(c, "session is still closing"); return}
				if x != nil ||
				   s["status"] != "offline" ||
				   s["native"] == "" ||
				   s["can_load"] != "1" {
					fail(c, "need an offline native session with loadSession"); return
				}
				if launch(s, m.environment) == nil {fail(c, "cannot relaunch agent"); return}
				query(
					"update sessions set status='starting',error='',commands='' where id=?",
					r.id,
				)
				wait_for_start(c, r.id)
			case nil:
				fail(c, "invalid delivery", 2)
			}
		case "read":
			if r.mode != "" &&
			   r.mode != "--events" &&
			   r.mode != "--packet" &&
			   r.mode != "--config" &&
			   r.mode != "--commands" {fail(c, "invalid read mode", 2); return}
			read_session(c, r, s)
		case "stop":
			if r.mode != "" &&
			   (r.mode != "--close" || r.turn != "") {fail(c, "invalid stop mode", 2); return}
			stop(c, agent(r.id), r)
		case:
			fail(c, "unknown command", 2)
		}
	}
}
