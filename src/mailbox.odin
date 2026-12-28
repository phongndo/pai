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

read_session :: proc(c: ^Peer, r: Request, s: Row) {
	switch r.mode {
	case "--commands":
		reply(c, Obj{"id" = r.id, "commands" = decode(s["commands"]), "status" = s["status"]})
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
		rows := query(
			`select id||':'||turn ref,sender,status,reason,
			prompt,case when ?='' then substr(result,1,65537) else result end result from turns
			where id=? and (?='' or turn=?) order by turn desc limit ?`,
			r.turn,
			r.id,
			r.turn,
			r.turn,
			dec(r.limit),
		)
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
			id, native, status, reason: string,
			turns:                      [dynamic]Row,
		}{s["id"], s["native"], s["status"], s["error"], rows})
	}
}

wait_for_start :: proc(c: ^Peer, id: string) {
	c.sid = keep(id)
	c.phase = .Waiting
	c.deadline = 0
	changed = true
}

wake :: proc(c: ^Peer) {
	if c.sid != "" {
		s := one(
			"select id,native,status,error,can_load,(select id||':'||max(turn) from turns where id=s.id) ref from sessions s where id=?",
			c.sid,
		)
		if s["status"] == "starting" {return}
		if s["error"] != "" {
			reply(c, s, 1)
			return
		}
		reply(c, s)
		return
	}
	for ref in c.refs {
		id, turn := ref_parts(ref)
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
					"ref" = cat(id, ":", dec(agent(id).turn)),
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
}

wait_turns :: proc(c: ^Peer, r: Request) {
	c.refs = make([dynamic]string, 0, len(r.args), heap)
	for ref in r.args {
		id, turn := ref_parts(ref)
		if session(id, r.cwd) == nil {
			fail(c, "unknown session in this directory", 3)
			return
		}
		t := one(
			`select id||':'||turn ref from turns where id=? and (?='' or turn=?)
			order by turn desc limit 1`,
			id,
			turn,
			turn,
		)
		if t == nil {
			fail(c, "unknown turn", 3)
			return
		}
		append(&c.refs, keep(t["ref"]))
	}
	c.phase = .Waiting
	c.deadline = 0 if r.timeout == 0 else ms() + r.timeout * 1000
	wake(c)
}

create :: proc(c: ^Peer, r: Request) {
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
	event(id, "", "created", r.parent)
	if context_packet != "" {enqueue(id, r.sender, context_packet)}
	query("commit")
	if launch(session(id, r.cwd), r.environment) == nil {
		query("update sessions set status='failed',error='launch failed' where id=?", id)
		fail(c, "cannot launch ACP process")
		return
	}
	wait_for_start(c, id)
}

send :: proc(c, x: ^Peer, r: Request, s: Row) {
	if r.mode == "--select" {
		select_option(c, x, r)
		return
	}
	if r.mode == "--resume" {
		if x != nil || s["native"] == "" || s["can_load"] != "1" {
			fail(c, "need an offline native session with loadSession")
			return
		}
		if launch(s, r.environment) == nil {
			fail(c, "cannot relaunch agent")
			return
		}
		query("update sessions set status='starting',error='' where id=?", r.id)
		wait_for_start(c, r.id)
		return
	}
	// Return the original receipt even after an ambiguous disconnect. A key
	// never authorizes another attempt at agent-side effects.
	if r.key != "" {
		t := one(
			`select t.turn,t.prompt from receipts r join turns t on r.turn=t.turn
			where r.id=? and r.sender=? and r.key=?`,
			r.id,
			r.sender,
			r.key,
		)
		if t != nil {
			if t["prompt"] != r.message {
				fail(c, "key already used with a different prompt", 2)
				return
			}
			reply(c, Row{"ref" = cat(r.id, ":", t["turn"]), "status" = "accepted"})
			return
		}
	}
	if x == nil || x.phase == .Initialize || x.phase == .Setup {
		fail(c, "session unavailable, check ls and send ID --resume")
		return
	}
	if len(r.message) == 0 || len(r.message) > 65536 {
		fail(c, "invalid message", 2)
		return
	}
	if !advertised(r.message, s["commands"]) {
		fail(c, "command not advertised, check read ID --commands")
		return
	}
	query("begin")
	ref := enqueue(r.id, r.sender, r.message, r.key)
	query("commit")
	reply(c, Row{"ref" = ref, "status" = "accepted"})
	dispatch(x)
}

stop :: proc(c, x: ^Peer, r: Request) {
	if r.mode == "--close" {
		if x == nil || x.phase != .Idle {
			fail(c, "close requires an idle agent")
			return
		}
		disconnect(x, "released")
		reply(c, Row{"status" = "offline"})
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
			query("commit")
			reply(c, Row{"status" = "cancelled", "ref" = t["ref"]})
			return
		}
		if t["status"] != "running" {
			fail(c, "turn not active", 3)
			return
		}
	}
	if x == nil || x.phase != .Running {
		fail(c, "no running turn", 3)
		return
	}
	cancel(x)
	reply(c, Row{"status" = "cancelling", "ref" = cat(r.id, ":", dec(x.turn))})
}

handle :: proc(c: ^Peer, r: Request) {
	if r.sender != "" && session(r.sender, r.cwd) == nil {
		fail(c, "sender outside this directory", 3)
		return
	}
	if r.limit < 1 || r.limit > 20 || r.timeout < 0 || r.timeout > 86400 || len(r.key) > 128 {
		fail(c, "invalid request bounds", 2)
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
			from sessions s where cwd=? order by rowid desc`,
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
		s := session(r.id, r.cwd)
		if s == nil {
			fail(c, "unknown session in this directory", 3)
			return
		}
		x := agent(r.id)
		switch r.cmd {
		case "send":
			send(c, x, r, s)
		case "read":
			read_session(c, r, s)
		case "stop":
			stop(c, x, r)
		case:
			fail(c, "unknown command", 2)
		}
	}
}
